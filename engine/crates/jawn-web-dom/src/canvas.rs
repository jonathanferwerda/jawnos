//! Canvas 2D core rasterizer for `jawn-web` (A7).
//!
//! A dependency-free RGBA canvas with source-over alpha blending, rectangle
//! and polygon fill, rectangle/line stroke, `globalAlpha` and clipping to the
//! canvas bounds. `Canvas2D` holds the drawing state (`fillStyle`/
//! `strokeStyle` from CSS colours, `lineWidth`, `globalAlpha` and a path) and
//! paints into a `Canvas`; `CanvasHub` installs the `__jawn_canvas_*` host
//! functions and the `jawnosCanvas` JS shim. `Canvas::image_data`/
//! `scene_node` and `CanvasHub::present` present a canvas's pixels into the
//! `jawn-ui` scene as a `Paint::Image` node scaled into its bounds. The path
//! also carries quadratic/cubic curves, `arc`, `rect`, a `save`/`restore`
//! state stack, linear/radial fill gradients and a rectangular clip region
//! (`clip()` from the current path's bounds).

use std::collections::{BTreeMap, BTreeSet};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use jawn_ui::{
    draw_text_styled, text_size_styled, Color, FontFamily, ImageData, Node, NodeId, Paint, Rect, Scene,
    TextAlign, TextStyle, GLYPH_HEIGHT,
};

use jawn_web_text::font::FontStack;
use jawn_web_core::runtime::{JsError, JsRuntime, JsValue};
use crate::style::parse_color;
use jawn_web_text::text::{raster_text_image, stack_for_family, stack_text_width};

/// Canvas 2D `globalCompositeOperation` modes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CompositeOp {
    SourceOver,
    SourceIn,
    SourceOut,
    SourceAtop,
    DestinationOver,
    DestinationIn,
    DestinationOut,
    DestinationAtop,
    Lighter,
    Copy,
    Xor,
    Multiply,
    Screen,
    Overlay,
    Darken,
    Lighten,
    ColorDodge,
    ColorBurn,
    HardLight,
    SoftLight,
    Difference,
    Exclusion,
    Hue,
    Saturation,
    Color,
    Luminosity,
}

impl CompositeOp {
    pub fn parse(name: &str) -> Option<CompositeOp> {
        let key = name.trim().to_ascii_lowercase();
        Some(match key.as_str() {
            "source-over" => CompositeOp::SourceOver,
            "source-in" => CompositeOp::SourceIn,
            "source-out" => CompositeOp::SourceOut,
            "source-atop" => CompositeOp::SourceAtop,
            "destination-over" => CompositeOp::DestinationOver,
            "destination-in" => CompositeOp::DestinationIn,
            "destination-out" => CompositeOp::DestinationOut,
            "destination-atop" => CompositeOp::DestinationAtop,
            "lighter" => CompositeOp::Lighter,
            "copy" => CompositeOp::Copy,
            "xor" => CompositeOp::Xor,
            "multiply" => CompositeOp::Multiply,
            "screen" => CompositeOp::Screen,
            "overlay" => CompositeOp::Overlay,
            "darken" => CompositeOp::Darken,
            "lighten" => CompositeOp::Lighten,
            "color-dodge" => CompositeOp::ColorDodge,
            "color-burn" => CompositeOp::ColorBurn,
            "hard-light" => CompositeOp::HardLight,
            "soft-light" => CompositeOp::SoftLight,
            "difference" => CompositeOp::Difference,
            "exclusion" => CompositeOp::Exclusion,
            "hue" => CompositeOp::Hue,
            "saturation" => CompositeOp::Saturation,
            "color" => CompositeOp::Color,
            "luminosity" => CompositeOp::Luminosity,
            _ => return None,
        })
    }

    pub fn name(self) -> &'static str {
        match self {
            CompositeOp::SourceOver => "source-over",
            CompositeOp::SourceIn => "source-in",
            CompositeOp::SourceOut => "source-out",
            CompositeOp::SourceAtop => "source-atop",
            CompositeOp::DestinationOver => "destination-over",
            CompositeOp::DestinationIn => "destination-in",
            CompositeOp::DestinationOut => "destination-out",
            CompositeOp::DestinationAtop => "destination-atop",
            CompositeOp::Lighter => "lighter",
            CompositeOp::Copy => "copy",
            CompositeOp::Xor => "xor",
            CompositeOp::Multiply => "multiply",
            CompositeOp::Screen => "screen",
            CompositeOp::Overlay => "overlay",
            CompositeOp::Darken => "darken",
            CompositeOp::Lighten => "lighten",
            CompositeOp::ColorDodge => "color-dodge",
            CompositeOp::ColorBurn => "color-burn",
            CompositeOp::HardLight => "hard-light",
            CompositeOp::SoftLight => "soft-light",
            CompositeOp::Difference => "difference",
            CompositeOp::Exclusion => "exclusion",
            CompositeOp::Hue => "hue",
            CompositeOp::Saturation => "saturation",
            CompositeOp::Color => "color",
            CompositeOp::Luminosity => "luminosity",
        }
    }
}

fn blend_channel(op: CompositeOp, cb: f64, cs: f64) -> f64 {
    match op {
        CompositeOp::Multiply => cb * cs,
        CompositeOp::Screen => cb + cs - cb * cs,
        CompositeOp::Overlay => {
            if cb <= 0.5 {
                2.0 * cb * cs
            } else {
                1.0 - 2.0 * (1.0 - cb) * (1.0 - cs)
            }
        }
        CompositeOp::Darken => cb.min(cs),
        CompositeOp::Lighten => cb.max(cs),
        CompositeOp::ColorDodge => {
            if cb <= 0.0 {
                0.0
            } else if cs >= 1.0 {
                1.0
            } else {
                (cb / (1.0 - cs)).min(1.0)
            }
        }
        CompositeOp::ColorBurn => {
            if cb >= 1.0 {
                1.0
            } else if cs <= 0.0 {
                0.0
            } else {
                1.0 - ((1.0 - cb) / cs).min(1.0)
            }
        }
        CompositeOp::HardLight => {
            if cs <= 0.5 {
                2.0 * cb * cs
            } else {
                1.0 - 2.0 * (1.0 - cb) * (1.0 - cs)
            }
        }
        CompositeOp::SoftLight => {
            if cs <= 0.5 {
                cb - (1.0 - 2.0 * cs) * cb * (1.0 - cb)
            } else {
                cb + (2.0 * cs - 1.0) * (if cb <= 0.25 {
                    ((16.0 * cb - 12.0) * cb + 4.0) * cb
                } else {
                    cb.sqrt()
                } - cb)
            }
        }
        CompositeOp::Difference => (cb - cs).abs(),
        CompositeOp::Exclusion => cb + cs - 2.0 * cb * cs,
        _ => cs,
    }
}

fn rgb_to_hsl(r: f64, g: f64, b: f64) -> (f64, f64, f64) {
    let max = r.max(g).max(b);
    let min = r.min(g).min(b);
    let l = (max + min) / 2.0;
    let d = max - min;
    if d == 0.0 {
        return (0.0, 0.0, l);
    }
    let s = if l > 0.5 {
        d / (2.0 - max - min)
    } else {
        d / (max + min)
    };
    let h = if max == r {
        ((g - b) / d) % 6.0
    } else if max == g {
        (b - r) / d + 2.0
    } else {
        (r - g) / d + 4.0
    };
    let h = (h / 6.0).rem_euclid(1.0);
    (h, s, l)
}

fn hsl_to_rgb(h: f64, s: f64, l: f64) -> (f64, f64, f64) {
    if s == 0.0 {
        return (l, l, l);
    }
    let q = if l < 0.5 {
        l * (1.0 + s)
    } else {
        l + s - l * s
    };
    let p = 2.0 * l - q;
    let channel = |t: f64| -> f64 {
        let t = t.rem_euclid(1.0);
        if t < 1.0 / 6.0 {
            p + (q - p) * 6.0 * t
        } else if t < 0.5 {
            q
        } else if t < 2.0 / 3.0 {
            p + (q - p) * (2.0 / 3.0 - t) * 6.0
        } else {
            p
        }
    };
    (channel(h + 1.0 / 3.0), channel(h), channel(h - 1.0 / 3.0))
}

fn lum(r: f64, g: f64, b: f64) -> f64 {
    0.3 * r + 0.59 * g + 0.11 * b
}

fn clip_color(r: f64, g: f64, b: f64) -> (f64, f64, f64) {
    let l = lum(r, g, b);
    let n = r.min(g).min(b);
    let x = r.max(g).max(b);
    if n < 0.0 && l != n {
        ((r - l) * l / (l - n) + l, (g - l) * l / (l - n) + l, (b - l) * l / (l - n) + l)
    } else if x > 1.0 && x != l {
        ((r - l) * (1.0 - l) / (x - l) + l, (g - l) * (1.0 - l) / (x - l) + l, (b - l) * (1.0 - l) / (x - l) + l)
    } else {
        (r, g, b)
    }
}

fn composite_pixel(op: CompositeOp, dst: Color, src: Color) -> Color {
    if src.a == 0 {
        return dst;
    }
    // An opaque source-over cover replaces the pixel with no blending math;
    // the screensaver's full-screen fills and sprite blits are mostly opaque.
    if src.a == 255 && matches!(op, CompositeOp::SourceOver) {
        return src;
    }
    // Source-over onto an opaque destination is a plain per-channel mix:
    // out = src * sa + dst * (1 - sa), with the destination alpha unchanged.
    // The screensaver's vignette and alpha overlays cover opaque frames.
    if matches!(op, CompositeOp::SourceOver) && dst.a == 255 {
        let sa = src.a as f64 / 255.0;
        let inv = 1.0 - sa;
        let mix = |cs: u8, cd: u8| -> u8 {
            // Non-negative mix; adding 0.5 before the cast rounds without the
            // out-of-line f64::round libm call (job 00001150).
            (cs as f64 * sa + cd as f64 * inv + 0.5).min(255.0) as u8
        };
        return Color::rgba(
            mix(src.r, dst.r),
            mix(src.g, dst.g),
            mix(src.b, dst.b),
            255,
        );
    }
    let sa = src.a as f64 / 255.0;
    let da = dst.a as f64 / 255.0;
    let (sr, sg, sb) = (src.r as f64 / 255.0, src.g as f64 / 255.0, src.b as f64 / 255.0);
    let (dr, dg, db) = (dst.r as f64 / 255.0, dst.g as f64 / 255.0, dst.b as f64 / 255.0);
    let (out_a, cr, cg, cb) = match op {
        CompositeOp::SourceOver => {
            let out_a = sa + da * (1.0 - sa);
            let mix = |cs: f64, cd: f64| if out_a <= 0.0 { 0.0 } else { (sa * cs + da * cd * (1.0 - sa)) / out_a };
            (out_a, mix(sr, dr), mix(sg, dg), mix(sb, db))
        }
        CompositeOp::Copy => (sa, sr, sg, sb),
        CompositeOp::DestinationOver => {
            let out_a = da + sa * (1.0 - da);
            let mix = |cs: f64, cd: f64| if out_a <= 0.0 { 0.0 } else { (da * cd + sa * cs * (1.0 - da)) / out_a };
            (out_a, mix(sr, dr), mix(sg, dg), mix(sb, db))
        }
        CompositeOp::SourceIn => (sa * da, sr, sg, sb),
        CompositeOp::DestinationIn => (da * sa, dr, dg, db),
        CompositeOp::SourceOut => (sa * (1.0 - da), sr, sg, sb),
        CompositeOp::DestinationOut => (da * (1.0 - sa), dr, dg, db),
        CompositeOp::SourceAtop => {
            let out_a = da;
            let mix = |cs: f64, cd: f64| if out_a <= 0.0 { 0.0 } else { (sa * cs + (1.0 - sa) * cd) };
            (out_a, mix(sr, dr), mix(sg, dg), mix(sb, db))
        }
        CompositeOp::DestinationAtop => {
            let out_a = sa;
            let mix = |cs: f64, cd: f64| if out_a <= 0.0 { 0.0 } else { (da * cd + (1.0 - da) * cs) };
            (out_a, mix(sr, dr), mix(sg, dg), mix(sb, db))
        }
        CompositeOp::Xor => {
            let out_a = sa * (1.0 - da) + da * (1.0 - sa);
            let mix = |cs: f64, cd: f64| if out_a <= 0.0 { 0.0 } else { (sa * cs * (1.0 - da) + da * cd * (1.0 - sa)) / out_a };
            (out_a, mix(sr, dr), mix(sg, dg), mix(sb, db))
        }
        CompositeOp::Lighter => {
            let out_a = (sa + da).min(1.0);
            let mix = |cs: f64, cd: f64| if out_a <= 0.0 { 0.0 } else { ((sa * cs + da * cd) / out_a).min(1.0) };
            (out_a, mix(sr, dr), mix(sg, dg), mix(sb, db))
        }
        CompositeOp::Hue | CompositeOp::Saturation | CompositeOp::Color | CompositeOp::Luminosity => {
            let (sh, ss, sl) = rgb_to_hsl(sr, sg, sb);
            let (dh, ds, dl) = rgb_to_hsl(dr, dg, db);
            let (h, s, l) = match op {
                CompositeOp::Hue => (sh, ds, dl),
                CompositeOp::Saturation => (dh, ss, dl),
                CompositeOp::Color => (sh, ss, dl),
                _ => (dh, ds, sl),
            };
            let (br, bg, bb) = hsl_to_rgb(h, s, l);
            let (br, bg, bb) = clip_color(br, bg, bb);
            let out_a = sa + da * (1.0 - sa);
            let mix = |bs: f64, cd: f64| if out_a <= 0.0 { 0.0 } else { (sa * bs + da * cd * (1.0 - sa)) / out_a };
            (out_a, mix(br, dr), mix(bg, dg), mix(bb, db))
        }
        _ => {
            let out_a = sa + da * (1.0 - sa);
            let mix = |cs: f64, cd: f64| {
                let bs = blend_channel(op, cd, cs);
                if out_a <= 0.0 { 0.0 } else { (sa * bs + da * cd * (1.0 - sa)) / out_a }
            };
            (out_a, mix(sr, dr), mix(sg, dg), mix(sb, db))
        }
    };
    let byte = |value: f64| (value * 255.0).round().clamp(0.0, 255.0) as u8;
    Color::rgba(byte(cr), byte(cg), byte(cb), byte(out_a))
}

/// An RGBA pixel buffer (`width * height * 4` bytes, transparent by default).
/// Canvas 2D fill rule (`nonzero` default, or `evenodd`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FillRule {
    Nonzero,
    EvenOdd,
}

impl FillRule {
    pub fn parse(name: &str) -> FillRule {
        if name.trim().eq_ignore_ascii_case("evenodd") || name.trim() == "even-odd" {
            FillRule::EvenOdd
        } else {
            FillRule::Nonzero
        }
    }
    pub fn name(self) -> &'static str {
        match self {
            FillRule::Nonzero => "nonzero",
            FillRule::EvenOdd => "evenodd",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Canvas {
    width: u32,
    height: u32,
    pixels: Vec<u8>,
    clip: Option<(i32, i32, i32, i32)>,
    /// Rasterised clip mask (255 = paint allowed), `width*height` bytes.
    clip_mask: Option<Vec<u8>>,
    composite: CompositeOp,
}

impl Canvas {
    pub fn new(width: u32, height: u32) -> Canvas {
        Canvas {
            width,
            height,
            pixels: vec![0; width as usize * height as usize * 4],
            clip: None,
            clip_mask: None,
            composite: CompositeOp::SourceOver,
        }
    }

    /// Build a canvas backing from a decoded image (used by `drawImage`).
    pub fn from_image_data(image: &ImageData) -> Canvas {
        let count = image.width as usize * image.height as usize;
        let mut pixels = Vec::with_capacity(count * 4);
        for color in image.pixels.iter().take(count) {
            pixels.extend_from_slice(&[color.r, color.g, color.b, color.a]);
        }
        pixels.resize(count * 4, 0);
        Canvas {
            width: image.width,
            height: image.height,
            pixels,
            clip: None,
            clip_mask: None,
            composite: CompositeOp::SourceOver,
        }
    }

    /// Restrict painting to `(x0, y0, x1, y1)` in device pixels; `None` clears
    /// the clip. Bounds are clamped to the canvas.
    pub fn set_clip_bounds(&mut self, bounds: Option<(i32, i32, i32, i32)>) {
        self.clip = bounds.map(|(x0, y0, x1, y1)| {
            let x0 = x0.clamp(0, self.width as i32);
            let y0 = y0.clamp(0, self.height as i32);
            let x1 = x1.clamp(0, self.width as i32).max(x0);
            let y1 = y1.clamp(0, self.height as i32).max(y0);
            (x0, y0, x1, y1)
        });
    }

    pub fn clip_bounds(&self) -> Option<(i32, i32, i32, i32)> {
        self.clip
    }

    pub fn set_clip_mask(&mut self, mask: Option<Vec<u8>>) {
        self.clip_mask = match mask {
            Some(m) if m.len() == self.width as usize * self.height as usize => Some(m),
            Some(_) => None,
            None => None,
        };
    }

    pub fn clip_mask(&self) -> Option<&[u8]> {
        self.clip_mask.as_deref()
    }

    fn clip_allows(&self, x: i32, y: i32) -> bool {
        if let Some(mask) = &self.clip_mask {
            let idx = y as usize * self.width as usize + x as usize;
            if mask.get(idx).copied().unwrap_or(0) == 0 {
                return false;
            }
        }
        true
    }

    pub fn set_composite_op(&mut self, op: CompositeOp) {
        self.composite = op;
    }

    pub fn composite_op(&self) -> CompositeOp {
        self.composite
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    /// The raw RGBA bytes (row-major, 4 bytes per pixel).
    pub fn pixels(&self) -> &[u8] {
        &self.pixels
    }

    pub fn pixel(&self, x: u32, y: u32) -> Option<Color> {
        if x >= self.width || y >= self.height {
            return None;
        }
        let index = ((y * self.width + x) * 4) as usize;
        let bytes = &self.pixels[index..index + 4];
        Some(Color::rgba(bytes[0], bytes[1], bytes[2], bytes[3]))
    }

    pub fn clear(&mut self) {
        self.pixels.fill(0);
    }

    /// Copy the RGBA buffer into a `jawn-ui` image for scene presentation.
    pub fn image_data(&self) -> ImageData {
        let pixels = self
            .pixels
            .chunks_exact(4)
            .map(|chunk| Color::rgba(chunk[0], chunk[1], chunk[2], chunk[3]))
            .collect();
        ImageData {
            width: self.width,
            height: self.height,
            pixels,
        }
    }

    /// A scene image node that paints this canvas into `bounds`.
    pub fn scene_node(&self, bounds: Rect) -> Node {
        Node::image(bounds, self.image_data())
    }

    /// A scene image node for this canvas plus the shared image buffer, so a
    /// retained host can replace the node's pixels without re-laying out the
    /// page (A4.7 canvas-only frames).
    pub fn scene_node_shared(&self, bounds: Rect) -> (Node, Arc<ImageData>) {
        let data = Arc::new(self.image_data());
        let node = Node {
            paint: Paint::Image { data: data.clone() },
            ..Node::fill(bounds, Color::TRANSPARENT)
        };
        (node, data)
    }

    /// Read a rectangular pixel region (`getImageData`); pixels outside the
    /// canvas are transparent.
    pub fn image_region(&self, x: i32, y: i32, width: i32, height: i32) -> ImageData {
        let width = width.clamp(0, 4096) as u32;
        let height = height.clamp(0, 4096) as u32;
        let mut pixels = Vec::with_capacity((width * height) as usize);
        for row in 0..height as i32 {
            for column in 0..width as i32 {
                let px = x + column;
                let py = y + row;
                let color = if px >= 0 && py >= 0 {
                    self.pixel(px as u32, py as u32).unwrap_or(Color::TRANSPARENT)
                } else {
                    Color::TRANSPARENT
                };
                pixels.push(color);
            }
        }
        ImageData {
            width,
            height,
            pixels,
        }
    }

    /// Replace a rectangular pixel region (`putImageData`), ignoring the clip
    /// and transform and clipped only to the canvas bounds.
    pub fn put_image_region(
        &mut self,
        x: i32,
        y: i32,
        width: u32,
        height: u32,
        pixels: &[Color],
    ) {
        for row in 0..height {
            for column in 0..width {
                let source = (row * width + column) as usize;
                let Some(color) = pixels.get(source) else {
                    return;
                };
                let px = x + column as i32;
                let py = y + row as i32;
                if px < 0 || py < 0 || px as u32 >= self.width || py as u32 >= self.height {
                    continue;
                }
                let index = ((py as u32 * self.width + px as u32) * 4) as usize;
                self.pixels[index] = color.r;
                self.pixels[index + 1] = color.g;
                self.pixels[index + 2] = color.b;
                self.pixels[index + 3] = color.a;
            }
        }
    }

    /// Clear a rectangle to transparent (`clearRect`).
    pub fn clear_rect(&mut self, x: i32, y: i32, width: i32, height: i32) {
        if width <= 0 || height <= 0 {
            return;
        }
        let mut x0 = x.max(0);
        let mut y0 = y.max(0);
        let mut x1 = x.saturating_add(width).min(self.width as i32);
        let mut y1 = y.saturating_add(height).min(self.height as i32);
        if let Some((cx0, cy0, cx1, cy1)) = self.clip {
            x0 = x0.max(cx0);
            y0 = y0.max(cy0);
            x1 = x1.min(cx1);
            y1 = y1.min(cy1);
        }
        // Fast path: clearing the whole canvas with no clip bounds or clip mask
        // zeroes the pixel buffer in one fill instead of a 4-byte slice per
        // pixel (the screensaver hide's full-screen clearRect, job 00000981).
        if self.clip.is_none()
            && self.clip_mask.is_none()
            && x0 == 0
            && y0 == 0
            && x1 == self.width as i32
            && y1 == self.height as i32
        {
            self.pixels.fill(0);
            return;
        }
        for row in y0..y1 {
            for column in x0..x1 {
                if !self.clip_allows(column, row) {
                    continue;
                }
                let index = ((row as u32 * self.width + column as u32) * 4) as usize;
                self.pixels[index..index + 4].fill(0);
            }
        }
    }

    /// Fill a rectangle with source-over alpha blending (`fillRect`).
    pub fn fill_rect(&mut self, x: i32, y: i32, width: i32, height: i32, color: Color) {
        if width <= 0 || height <= 0 || color.a == 0 {
            return;
        }
        let x0 = x.max(0);
        let y0 = y.max(0);
        let x1 = x.saturating_add(width).min(self.width as i32);
        let y1 = y.saturating_add(height).min(self.height as i32);
        if x0 >= x1 || y0 >= y1 {
            return;
        }
        // Opaque source-over with no clip mask writes the colour straight into
        // the pixel buffer, skipping the destination read and blend per pixel
        // (job 00001150: the screensaver's full-screen fills).
        if color.a == 255
            && matches!(self.composite, CompositeOp::SourceOver)
            && self.clip_mask.is_none()
        {
            let (cx0, cy0, cx1, cy1) = self
                .clip
                .unwrap_or((0, 0, self.width as i32, self.height as i32));
            let sx0 = x0.max(cx0);
            let sy0 = y0.max(cy0);
            let sx1 = x1.min(cx1);
            let sy1 = y1.min(cy1);
            if sx0 < sx1 && sy0 < sy1 {
                let rgba = [color.r, color.g, color.b, 255];
                let row_len = (sx1 - sx0) as usize * 4;
                for row in sy0..sy1 {
                    let start = ((row as u32 * self.width + sx0 as u32) * 4) as usize;
                    let slice = &mut self.pixels[start..start + row_len];
                    for pixel in slice.chunks_exact_mut(4) {
                        pixel.copy_from_slice(&rgba);
                    }
                }
            }
            return;
        }
        for row in y0..y1 {
            for column in x0..x1 {
                self.blend_pixel(column, row, color);
            }
        }
    }

    /// Fill a rectangle with a per-pixel colour (gradients, patterns).
    pub fn fill_rect_paint(
        &mut self,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        paint: impl Fn(i32, i32) -> Color,
    ) {
        if width <= 0 || height <= 0 {
            return;
        }
        let x0 = x.max(0);
        let y0 = y.max(0);
        let x1 = x.saturating_add(width).min(self.width as i32);
        let y1 = y.saturating_add(height).min(self.height as i32);
        for row in y0..y1 {
            for column in x0..x1 {
                let color = paint(column, row);
                self.blend_pixel(column, row, color);
            }
        }
    }

    /// Stroke a rectangle border of `line_width` inside its box (`strokeRect`).
    pub fn stroke_rect(
        &mut self,
        x: i32,
        y: i32,
        width: i32,
        height: i32,
        color: Color,
        line_width: i32,
    ) {
        if width <= 0 || height <= 0 || line_width <= 0 {
            return;
        }
        let thickness = line_width.min(width).min(height);
        self.fill_rect(x, y, width, thickness, color);
        if height > thickness {
            self.fill_rect(x, y + height - thickness, width, thickness, color);
        }
        let inner_height = height - 2 * thickness;
        if inner_height > 0 {
            self.fill_rect(x, y + thickness, thickness, inner_height, color);
            if width > thickness {
                self.fill_rect(
                    x + width - thickness,
                    y + thickness,
                    thickness,
                    inner_height,
                    color,
                );
            }
        }
    }

    /// Draw a line of `line_width` pixels (Bresenham, each pixel painted once).
    pub fn stroke_line(
        &mut self,
        x0: i32,
        y0: i32,
        x1: i32,
        y1: i32,
        color: Color,
        line_width: i32,
    ) {
        if line_width <= 0 || color.a == 0 {
            return;
        }
        let offset_low = (line_width - 1) / 2;
        let offset_high = line_width - 1 - offset_low;
        let mut pixels = BTreeSet::new();
        let mut x = x0;
        let mut y = y0;
        let dx = (x1 - x0).abs();
        let sx = if x0 < x1 { 1 } else { -1 };
        let dy = -(y1 - y0).abs();
        let sy = if y0 < y1 { 1 } else { -1 };
        let mut err = dx + dy;
        loop {
            for oy in -offset_low..=offset_high {
                for ox in -offset_low..=offset_high {
                    pixels.insert((x + ox, y + oy));
                }
            }
            if x == x1 && y == y1 {
                break;
            }
            let e2 = 2 * err;
            if e2 >= dy {
                err += dy;
                x += sx;
            }
            if e2 <= dx {
                err += dx;
                y += sy;
            }
        }
        for (px, py) in pixels {
            self.blend_pixel(px, py, color);
        }
    }

    /// Fill a polygon (even-odd scanline fill).
    pub fn fill_polygon(&mut self, points: &[(i32, i32)], color: Color) {
        if points.len() < 3 || color.a == 0 {
            return;
        }
        self.fill_polygon_paint(points, |_, _| color);
    }

    /// Fill a polygon with a per-pixel colour (gradients).
    pub fn fill_polygon_paint(
        &mut self,
        points: &[(i32, i32)],
        paint: impl Fn(i32, i32) -> Color,
    ) {
        if points.len() < 3 {
            return;
        }
        let subpaths = [points];
        self.fill_subpaths_paint(&subpaths, FillRule::EvenOdd, paint);
    }

    /// Fill several subpaths as one path honouring `rule`: crossings are
    /// accumulated across ALL subpaths (winding number for
    /// `Nonzero`, parity for `EvenOdd`), so holes work.
    pub fn fill_subpaths_paint(
        &mut self,
        subpaths: &[&[(i32, i32)]],
        rule: FillRule,
        paint: impl Fn(i32, i32) -> Color,
    ) {
        let mut min_y = i32::MAX;
        let mut max_y = i32::MIN;
        for sub in subpaths {
            for &(_, y) in *sub {
                min_y = min_y.min(y);
                max_y = max_y.max(y);
            }
        }
        if min_y == i32::MAX {
            return;
        }
        let y_start = min_y.max(0);
        let y_end = max_y.min(self.height as i32);
        for y in y_start..y_end {
            let sample = y as f64 + 0.5;
            // (x, winding delta): +1 descending edge, -1 ascending.
            let mut crossings: Vec<(f64, i32)> = Vec::new();
            for points in subpaths {
                if points.len() < 2 {
                    continue;
                }
                for index in 0..points.len() {
                    let (x0, y0) = points[index];
                    let (x1, y1) = points[(index + 1) % points.len()];
                    let y0f = y0 as f64;
                    let y1f = y1 as f64;
                    let delta = if y0f <= sample && y1f > sample {
                        1
                    } else if y1f <= sample && y0f > sample {
                        -1
                    } else {
                        continue;
                    };
                    let x = x0 as f64 + (sample - y0f) * (x1 as f64 - x0 as f64) / (y1f - y0f);
                    crossings.push((x, delta));
                }
            }
            crossings.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
            let mut winding: i32 = 0;
            for index in 0..crossings.len() {
                winding += crossings[index].1;
                let Some((left, _)) = crossings.get(index) else { break };
                let Some((right, _)) = crossings.get(index + 1) else { break };
                let inside = match rule {
                    FillRule::Nonzero => winding != 0,
                    FillRule::EvenOdd => index % 2 == 0,
                };
                if !inside {
                    continue;
                }
                let start = ((*left - 0.5).ceil() as i32).max(0);
                let end = ((*right - 0.5).ceil() as i32).min(self.width as i32);
                for x in start..end {
                    let color = paint(x, y);
                    self.blend_pixel(x, y, color);
                }
            }
        }
    }

    /// Fill several subpaths with one colour honouring `rule`.
    pub fn fill_subpaths(&mut self, subpaths: &[&[(i32, i32)]], rule: FillRule, color: Color) {
        if color.a == 0 {
            return;
        }
        let mut min_y = i32::MAX;
        let mut max_y = i32::MIN;
        for sub in subpaths {
            for &(_, y) in *sub {
                min_y = min_y.min(y);
                max_y = max_y.max(y);
            }
        }
        if min_y == i32::MAX {
            return;
        }
        let y_start = min_y.max(0);
        let y_end = max_y.min(self.height as i32);
        for y in y_start..y_end {
            let sample = y as f64 + 0.5;
            let mut crossings: Vec<(f64, i32)> = Vec::new();
            for points in subpaths {
                if points.len() < 2 {
                    continue;
                }
                for index in 0..points.len() {
                    let (x0, y0) = points[index];
                    let (x1, y1) = points[(index + 1) % points.len()];
                    let y0f = y0 as f64;
                    let y1f = y1 as f64;
                    let delta = if y0f <= sample && y1f > sample {
                        1
                    } else if y1f <= sample && y0f > sample {
                        -1
                    } else {
                        continue;
                    };
                    let x = x0 as f64 + (sample - y0f) * (x1 as f64 - x0 as f64) / (y1f - y0f);
                    crossings.push((x, delta));
                }
            }
            crossings.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
            let mut winding: i32 = 0;
            for index in 0..crossings.len() {
                winding += crossings[index].1;
                let Some((left, _)) = crossings.get(index) else { break };
                let Some((right, _)) = crossings.get(index + 1) else { break };
                let inside = match rule {
                    FillRule::Nonzero => winding != 0,
                    FillRule::EvenOdd => index % 2 == 0,
                };
                if !inside {
                    continue;
                }
                let start = ((*left - 0.5).ceil() as i32).max(0);
                let end = ((*right - 0.5).ceil() as i32).min(self.width as i32);
                for x in start..end {
                    self.blend_pixel(x, y, color);
                }
            }
        }
    }

    fn blend_pixel(&mut self, x: i32, y: i32, src: Color) {
        if x < 0 || y < 0 || x >= self.width as i32 || y >= self.height as i32 || src.a == 0 {
            return;
        }
        if let Some((x0, y0, x1, y1)) = self.clip {
            if x < x0 || y < y0 || x >= x1 || y >= y1 {
                return;
            }
        }
        if !self.clip_allows(x, y) {
            return;
        }
        let index = ((y as u32 * self.width + x as u32) * 4) as usize;
        if src.a == 255 && matches!(self.composite, CompositeOp::SourceOver) {
            self.pixels[index] = src.r;
            self.pixels[index + 1] = src.g;
            self.pixels[index + 2] = src.b;
            self.pixels[index + 3] = 255;
            return;
        }
        let dst = Color::rgba(
            self.pixels[index],
            self.pixels[index + 1],
            self.pixels[index + 2],
            self.pixels[index + 3],
        );
        let out = composite_pixel(self.composite, dst, src);
        self.pixels[index] = out.r;
        self.pixels[index + 1] = out.g;
        self.pixels[index + 2] = out.b;
        self.pixels[index + 3] = out.a;
    }
}

impl jawn_ui::RenderTarget for Canvas {
    fn clear(&mut self, color: Color) {
        self.pixels.fill(0);
        if color.a != 0 {
            Canvas::fill_rect(self, 0, 0, self.width as i32, self.height as i32, color);
        }
    }

    fn clear_rect(&mut self, rect: Rect, color: Color) {
        Canvas::clear_rect(self, rect.x, rect.y, rect.width, rect.height);
        if color.a != 0 {
            Canvas::fill_rect(self, rect.x, rect.y, rect.width, rect.height, color);
        }
    }

    fn fill_rect(&mut self, rect: Rect, color: Color) {
        Canvas::fill_rect(self, rect.x, rect.y, rect.width, rect.height, color);
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum PathCommand {
    MoveTo(i32, i32),
    LineTo(i32, i32),
    ClosePath,
}

/// A 2D affine matrix `[a c e; b d f]`, matching the Canvas 2D transform
/// parameter order.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Affine {
    a: f64,
    b: f64,
    c: f64,
    d: f64,
    e: f64,
    f: f64,
}

impl Affine {
    fn identity() -> Affine {
        Affine {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            e: 0.0,
            f: 0.0,
        }
    }

    fn apply(&self, x: f64, y: f64) -> (f64, f64) {
        (
            self.a * x + self.c * y + self.e,
            self.b * x + self.d * y + self.f,
        )
    }

    fn multiply(&self, other: &Affine) -> Affine {
        Affine {
            a: self.a * other.a + self.c * other.b,
            b: self.b * other.a + self.d * other.b,
            c: self.a * other.c + self.c * other.d,
            d: self.b * other.c + self.d * other.d,
            e: self.a * other.e + self.c * other.f + self.e,
            f: self.b * other.e + self.d * other.f + self.f,
        }
    }

    fn is_axis_aligned(&self) -> bool {
        self.b == 0.0 && self.c == 0.0
    }

    /// The inverse transform, or `None` when singular. Used to sample
    /// gradients/patterns in user space from device pixel centres.
    fn inverse(&self) -> Option<Affine> {
        let det = self.a * self.d - self.b * self.c;
        if !det.is_finite() || det == 0.0 {
            return None;
        }
        Some(Affine {
            a: self.d / det,
            b: -self.b / det,
            c: -self.c / det,
            d: self.a / det,
            e: (self.c * self.f - self.d * self.e) / det,
            f: (self.b * self.e - self.a * self.f) / det,
        })
    }

    /// `sqrt(|det|)` — the average linear scale of this transform.
    fn uniform_scale(&self) -> f64 {
        let det = self.a * self.d - self.b * self.c;
        if det.is_finite() {
            det.abs().sqrt()
        } else {
            1.0
        }
    }
}

/// A linear or radial gradient coordinate pair.
#[derive(Clone, Copy, Debug, PartialEq)]
pub enum GradientKind {
    Linear { x0: f64, y0: f64, x1: f64, y1: f64 },
    Radial { x0: f64, y0: f64, r0: f64, x1: f64, y1: f64, r1: f64 },
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct GradientStop {
    pub offset: f64,
    pub color: Color,
}

/// A fill gradient with sorted colour stops (offsets 0..=1).
#[derive(Clone, Debug, PartialEq)]
pub struct Gradient {
    kind: GradientKind,
    stops: Vec<GradientStop>,
}

impl Gradient {
    pub fn linear(x0: f64, y0: f64, x1: f64, y1: f64) -> Gradient {
        Gradient {
            kind: GradientKind::Linear { x0, y0, x1, y1 },
            stops: Vec::new(),
        }
    }

    pub fn radial(x0: f64, y0: f64, r0: f64, x1: f64, y1: f64, r1: f64) -> Gradient {
        Gradient {
            kind: GradientKind::Radial { x0, y0, r0, x1, y1, r1 },
            stops: Vec::new(),
        }
    }

    pub fn kind(&self) -> GradientKind {
        self.kind
    }

    pub fn stops(&self) -> &[GradientStop] {
        &self.stops
    }

    /// Add a colour stop at `offset` in 0..=1; returns false when invalid.
    pub fn add_color_stop(&mut self, offset: f64, color: Color) -> bool {
        if !offset.is_finite() || !(0.0..=1.0).contains(&offset) {
            return false;
        }
        self.stops.push(GradientStop { offset, color });
        self.stops.sort_by(|left, right| {
            left.offset
                .partial_cmp(&right.offset)
                .unwrap_or(std::cmp::Ordering::Equal)
        });
        true
    }

    /// The gradient colour at a device pixel (pixel centres are sampled).
    pub fn color_at(&self, x: i32, y: i32) -> Color {
        self.color_at_point(x as f64 + 0.5, y as f64 + 0.5)
    }

    /// The gradient colour at a point in the gradient's own (user)
    /// coordinate space.
    pub fn color_at_point(&self, x: f64, y: f64) -> Color {
        self.color_at_offset(self.parameter_at(x, y))
    }

    /// Fill an axis-aligned device rectangle where the pixel centre
    /// `(px + 0.5, py + 0.5)` maps to user space
    /// `((px + 0.5 - e) / a, (py + 0.5 - f) / d)` (the inverse of an
    /// axis-aligned transform). The gradient is sampled into a 256-entry LUT
    /// once per fill so the pixel loop does no colour interpolation, and
    /// linear gradients step the parameter across each row (job 00001150:
    /// the screensaver's full-screen sky/ground/vignette fills).
    fn fill_device_rect(
        &self,
        canvas: &mut Canvas,
        min_x: i32,
        min_y: i32,
        max_x: i32,
        max_y: i32,
        inv_a: f64,
        inv_d: f64,
        e: f64,
        f: f64,
        alpha: u8,
    ) {
        let mut x_start = min_x.max(0);
        let mut y_start = min_y.max(0);
        let mut x_end = max_x.min(canvas.width as i32);
        let mut y_end = max_y.min(canvas.height as i32);
        if let Some((cx0, cy0, cx1, cy1)) = canvas.clip {
            x_start = x_start.max(cx0);
            y_start = y_start.max(cy0);
            x_end = x_end.min(cx1);
            y_end = y_end.min(cy1);
        }
        if x_start >= x_end || y_start >= y_end {
            return;
        }
        let mut lut = [Color::TRANSPARENT; 256];
        for (index, slot) in lut.iter_mut().enumerate() {
            let mut color = self.color_at_offset(index as f64 / 255.0);
            if alpha != 255 {
                color.a = (color.a as u32 * alpha as u32 / 255) as u8;
            }
            *slot = color;
        }
        let sample = |t: f64| -> Color { lut[((t.clamp(0.0, 1.0) * 255.0 + 0.5) as usize).min(255)] };
        let clip_mask = canvas.clip_mask.take();
        let opaque_over = matches!(canvas.composite, CompositeOp::SourceOver);
        let dst_width = canvas.width as usize;
        let paint = |canvas: &mut Canvas, px: i32, py: i32, color: Color| {
            if color.a == 0 {
                return;
            }
            let dst_index = py as usize * dst_width + px as usize;
            if let Some(mask) = &clip_mask {
                if mask.get(dst_index).copied().unwrap_or(0) == 0 {
                    return;
                }
            }
            let index = dst_index * 4;
            if color.a == 255 && opaque_over {
                canvas.pixels[index] = color.r;
                canvas.pixels[index + 1] = color.g;
                canvas.pixels[index + 2] = color.b;
                canvas.pixels[index + 3] = 255;
                return;
            }
            let dst = Color::rgba(
                canvas.pixels[index],
                canvas.pixels[index + 1],
                canvas.pixels[index + 2],
                canvas.pixels[index + 3],
            );
            let out = composite_pixel(canvas.composite, dst, color);
            canvas.pixels[index] = out.r;
            canvas.pixels[index + 1] = out.g;
            canvas.pixels[index + 2] = out.b;
            canvas.pixels[index + 3] = out.a;
        };
        match self.kind {
            GradientKind::Linear { x0, y0, x1, y1 } => {
                let dx = x1 - x0;
                let dy = y1 - y0;
                let length_sq = dx * dx + dy * dy;
                if length_sq <= 0.0 {
                    let color = lut[0];
                    for py in y_start..y_end {
                        for px in x_start..x_end {
                            paint(canvas, px, py, color);
                        }
                    }
                } else {
                    let step_x = (inv_a * dx) / length_sq;
                    let step_y = (inv_d * dy) / length_sq;
                    let user_x0 = (x_start as f64 + 0.5 - e) * inv_a;
                    let user_y0 = (y_start as f64 + 0.5 - f) * inv_d;
                    let row0 = ((user_x0 - x0) * dx + (user_y0 - y0) * dy) / length_sq;
                    for py in y_start..y_end {
                        let mut t = row0 + step_y * (py - y_start) as f64;
                        for px in x_start..x_end {
                            let color = sample(t);
                            paint(canvas, px, py, color);
                            t += step_x;
                        }
                    }
                }
            }
            GradientKind::Radial { x0, y0, r0, x1, y1, r1 } => {
                let span = r1 - r0;
                if span <= 0.0 {
                    let color = lut[0];
                    for py in y_start..y_end {
                        for px in x_start..x_end {
                            paint(canvas, px, py, color);
                        }
                    }
                } else if (x1 - x0).abs() < 1e-12 && (y1 - y0).abs() < 1e-12 {
                    // Concentric radial gradient: t = (distance - r0) / span,
                    // the same root the general quadratic gives with d = 0.
                    for py in y_start..y_end {
                        let uy = (py as f64 + 0.5 - f) * inv_d - y0;
                        let uy2 = uy * uy;
                        for px in x_start..x_end {
                            let ux = (px as f64 + 0.5 - e) * inv_a - x0;
                            let color = sample(((ux * ux + uy2).sqrt() - r0) / span);
                            paint(canvas, px, py, color);
                        }
                    }
                } else {
                    for py in y_start..y_end {
                        let uy = (py as f64 + 0.5 - f) * inv_d;
                        for px in x_start..x_end {
                            let ux = (px as f64 + 0.5 - e) * inv_a;
                            let color = sample(self.parameter_at(ux, uy));
                            paint(canvas, px, py, color);
                        }
                    }
                }
            }
        }
        canvas.clip_mask = clip_mask;
    }

    fn parameter_at(&self, x: f64, y: f64) -> f64 {
        let t = match self.kind {
            GradientKind::Linear { x0, y0, x1, y1 } => {
                let dx = x1 - x0;
                let dy = y1 - y0;
                let length_sq = dx * dx + dy * dy;
                if length_sq <= 0.0 {
                    0.0
                } else {
                    ((x - x0) * dx + (y - y0) * dy) / length_sq
                }
            }
            GradientKind::Radial { x0, y0, r0, x1, y1, r1 } => {
                // Solve |P - (C0 + t*d)| = r0 + t*(r1-r0) for t,
                // honouring the focal centre/radius (x0,y0,r0), not just
                // the outer circle.
                let span = r1 - r0;
                if span <= 0.0 {
                    0.0
                } else {
                    let dcx = x1 - x0;
                    let dcy = y1 - y0;
                    let fx = x - x0;
                    let fy = y - y0;
                    let a = dcx * dcx + dcy * dcy - span * span;
                    let b = -2.0 * (fx * dcx + fy * dcy + r0 * span);
                    let c = fx * fx + fy * fy - r0 * r0;
                    if a.abs() < 1e-12 {
                        if b.abs() < 1e-12 {
                            0.0
                        } else {
                            -c / b
                        }
                    } else {
                        let disc = b * b - 4.0 * a * c;
                        if disc < 0.0 {
                            0.0
                        } else {
                            let root = disc.sqrt();
                            let t1 = (-b + root) / (2.0 * a);
                            let t2 = (-b - root) / (2.0 * a);
                            // The outer intersection gives the gradient
                            // parameter; clamp handles points past it.
                            t1.max(t2)
                        }
                    }
                }
            }
        };
        t.clamp(0.0, 1.0)
    }

    fn color_at_offset(&self, t: f64) -> Color {
        let Some(first) = self.stops.first() else {
            return Color::TRANSPARENT;
        };
        if t <= first.offset {
            return first.color;
        }
        if self.stops.len() == 2 {
            let (left, right) = (&self.stops[0], &self.stops[1]);
            if t >= right.offset {
                return right.color;
            }
            let span = right.offset - left.offset;
            let fraction = if span <= 0.0 {
                0.0
            } else {
                (t - left.offset) / span
            };
            let lerp = |a: u8, b: u8| -> u8 {
                (a as f64 + (b as f64 - a as f64) * fraction + 0.5)
                    .min(255.0) as u8
            };
            return Color::rgba(
                lerp(left.color.r, right.color.r),
                lerp(left.color.g, right.color.g),
                lerp(left.color.b, right.color.b),
                lerp(left.color.a, right.color.a),
            );
        }
        for pair in self.stops.windows(2) {
            let (left, right) = (pair[0], pair[1]);
            if t <= right.offset {
                let span = right.offset - left.offset;
                let fraction = if span <= 0.0 {
                    0.0
                } else {
                    (t - left.offset) / span
                };
                let lerp = |a: u8, b: u8| -> u8 {
                    (a as f64 + (b as f64 - a as f64) * fraction)
                        .round()
                        .clamp(0.0, 255.0) as u8
                };
                return Color::rgba(
                    lerp(left.color.r, right.color.r),
                    lerp(left.color.g, right.color.g),
                    lerp(left.color.b, right.color.b),
                    lerp(left.color.a, right.color.a),
                );
            }
        }
        self.stops
            .last()
            .map(|stop| stop.color)
            .unwrap_or(Color::TRANSPARENT)
    }
}

/// A repeating bitmap pattern (`createPattern`) captured from another canvas.
#[derive(Clone, Debug, PartialEq)]
pub struct Pattern {
    width: u32,
    height: u32,
    pixels: Vec<Color>,
    repetition: String,
}

impl Pattern {
    pub fn new(width: u32, height: u32, pixels: Vec<Color>, repetition: &str) -> Pattern {
        let repetition = match repetition.trim().to_ascii_lowercase().as_str() {
            "repeat-x" => "repeat-x",
            "repeat-y" => "repeat-y",
            "no-repeat" => "no-repeat",
            _ => "repeat",
        }
        .to_string();
        Pattern {
            width: width.max(1),
            height: height.max(1),
            pixels,
            repetition,
        }
    }

    pub fn repetition(&self) -> &str {
        &self.repetition
    }

    fn color_at(&self, x: i32, y: i32) -> Option<Color> {
        let w = self.width as i32;
        let h = self.height as i32;
        if w <= 0 || h <= 0 || self.pixels.is_empty() {
            return Some(Color::TRANSPARENT);
        }
        let (px, py) = match self.repetition.as_str() {
            "no-repeat" => {
                if x < 0 || y < 0 || x >= w || y >= h {
                    return None;
                }
                (x, y)
            }
            "repeat-x" => {
                if y < 0 || y >= h {
                    return None;
                }
                (x.rem_euclid(w), y)
            }
            "repeat-y" => {
                if x < 0 || x >= w {
                    return None;
                }
                (x, y.rem_euclid(h))
            }
            _ => (x.rem_euclid(w), y.rem_euclid(h)),
        };
        self.pixels
            .get((py as u32 * self.width + px as u32) as usize)
            .copied()
            .or(Some(Color::TRANSPARENT))
    }
}

/// Saved drawing state for `Canvas2D::save`/`restore`.
#[derive(Clone, Debug, PartialEq)]
struct Canvas2DState {
    fill_style: Color,
    fill_gradient: Option<Gradient>,
    fill_pattern: Option<Pattern>,
    stroke_style: Color,
    line_width: f64,
    line_cap: String,
    line_join: String,
    miter_limit: f64,
    global_alpha: u8,
    composite: CompositeOp,
    shadow_blur: f64,
    shadow_color: Color,
    shadow_offset_x: f64,
    shadow_offset_y: f64,
    dash: Vec<f64>,
    dash_offset: f64,
    transform: Affine,
    clip_bounds: Option<(i32, i32, i32, i32)>,
    clip_mask: Option<Vec<u8>>,
    font: String,
    font_scale: i32,
    font_family: FontFamily,
    font_families: String,
    text_align: String,
    text_baseline: String,
}

/// A Canvas 2D drawing state over one [`Canvas`].
#[derive(Clone, Debug)]
pub struct Canvas2D {
    canvas: Canvas,
    fill_style: Color,
    fill_gradient: Option<Gradient>,
    fill_pattern: Option<Pattern>,
    stroke_style: Color,
    line_width: f64,
    line_cap: String,
    line_join: String,
    miter_limit: f64,
    global_alpha: u8,
    composite: CompositeOp,
    shadow_blur: f64,
    shadow_color: Color,
    shadow_offset_x: f64,
    shadow_offset_y: f64,
    dash: Vec<f64>,
    dash_offset: f64,
    transform: Affine,
    clip_bounds: Option<(i32, i32, i32, i32)>,
    clip_mask: Option<Vec<u8>>,
    path: Vec<PathCommand>,
    saved: Vec<Canvas2DState>,
    font: String,
    font_scale: i32,
    font_family: FontFamily,
    font_families: String,
    font_stack_override: Option<Arc<FontStack>>,
    text_align: String,
    text_baseline: String,
}

impl Canvas2D {
    pub fn new(width: u32, height: u32) -> Canvas2D {
        Canvas2D {
            canvas: Canvas::new(width, height),
            fill_style: Color::BLACK,
            fill_gradient: None,
            fill_pattern: None,
            stroke_style: Color::BLACK,
            line_width: 1.0,
            line_cap: "butt".to_string(),
            line_join: "miter".to_string(),
            miter_limit: 10.0,
            global_alpha: 255,
            composite: CompositeOp::SourceOver,
            shadow_blur: 0.0,
            shadow_color: Color::rgba(0, 0, 0, 0),
            shadow_offset_x: 0.0,
            shadow_offset_y: 0.0,
            dash: Vec::new(),
            dash_offset: 0.0,
            transform: Affine::identity(),
            clip_bounds: None,
            clip_mask: None,
            path: Vec::new(),
            saved: Vec::new(),
            font: "10px sans-serif".to_string(),
            font_scale: 1,
            font_family: FontFamily::Proportional,
            font_families: "sans-serif".to_string(),
            font_stack_override: None,
            text_align: "start".to_string(),
            text_baseline: "alphabetic".to_string(),
        }
    }

    pub fn canvas(&self) -> &Canvas {
        &self.canvas
    }

    pub fn into_canvas(self) -> Canvas {
        self.canvas
    }

    pub fn fill_style(&self) -> Color {
        self.fill_style
    }

    pub fn stroke_style(&self) -> Color {
        self.stroke_style
    }

    pub fn line_width(&self) -> f64 {
        self.line_width
    }

    /// Effective device-pixel stroke width: user `lineWidth` scaled by
    /// `sqrt(|det(CTM)|)` (at least 1 so fractional widths stay visible).
    fn device_line_width(&self) -> i32 {
        let scaled = self.line_width * self.transform.uniform_scale();
        if !scaled.is_finite() || scaled <= 0.0 {
            1
        } else {
            scaled.round().max(1.0).min(1024.0) as i32
        }
    }

    fn device_line_width_f(&self) -> f64 {
        (self.line_width * self.transform.uniform_scale()).max(0.0)
    }

    pub fn global_alpha(&self) -> u8 {
        self.global_alpha
    }

    pub fn fill_gradient(&self) -> Option<&Gradient> {
        self.fill_gradient.as_ref()
    }

    pub fn line_cap(&self) -> &str {
        &self.line_cap
    }

    pub fn line_join(&self) -> &str {
        &self.line_join
    }

    pub fn miter_limit(&self) -> f64 {
        self.miter_limit
    }

    pub fn composite(&self) -> CompositeOp {
        self.composite
    }

    pub fn shadow_blur(&self) -> f64 {
        self.shadow_blur
    }

    pub fn shadow_color(&self) -> Color {
        self.shadow_color
    }

    pub fn shadow_offset_x(&self) -> f64 {
        self.shadow_offset_x
    }

    pub fn shadow_offset_y(&self) -> f64 {
        self.shadow_offset_y
    }

    /// Set `fillStyle` from a CSS colour; returns false when unparsed.
    pub fn set_fill_style(&mut self, value: &str) -> bool {
        match parse_color(value) {
            Some(color) => {
                self.fill_style = color;
                self.fill_gradient = None;
                self.fill_pattern = None;
                true
            }
            None => false,
        }
    }

    pub fn set_fill_color(&mut self, color: Color) {
        self.fill_style = color;
        self.fill_gradient = None;
        self.fill_pattern = None;
    }

    /// Use a gradient as the fill style until a colour is set.
    pub fn set_fill_gradient(&mut self, gradient: Gradient) {
        self.fill_gradient = Some(gradient);
        self.fill_pattern = None;
    }

    pub fn clear_fill_gradient(&mut self) {
        self.fill_gradient = None;
    }

    /// Use a repeating bitmap pattern as the fill style.
    pub fn set_fill_pattern(&mut self, pattern: Pattern) {
        self.fill_pattern = Some(pattern);
        self.fill_gradient = None;
    }

    pub fn fill_pattern(&self) -> Option<&Pattern> {
        self.fill_pattern.as_ref()
    }

    pub fn clip_bounds(&self) -> Option<(i32, i32, i32, i32)> {
        self.clip_bounds
    }

    /// Restrict painting to a device-pixel rectangle, intersecting any current
    /// clip.
    pub fn clip_rect(&mut self, x: i32, y: i32, width: i32, height: i32) {
        if width <= 0 || height <= 0 {
            return;
        }
        let corners = self.transformed_rect(x, y, width, height);
        let min_x = corners.iter().map(|point| point.0).min().unwrap_or(0);
        let max_x = corners.iter().map(|point| point.0).max().unwrap_or(0);
        let min_y = corners.iter().map(|point| point.1).min().unwrap_or(0);
        let max_y = corners.iter().map(|point| point.1).max().unwrap_or(0);
        self.intersect_clip(min_x, min_y, max_x, max_y);
    }

    /// Clip to the current path rasterised as a mask (nonzero rule).
    pub fn clip(&mut self) {
        self.clip_with_rule(FillRule::Nonzero);
    }

    /// Clip to the current path honouring `rule`, intersected with any
    /// existing clip. The path is rasterised into an alpha mask on a
    /// scratch canvas, so circular/irregular clips keep their shape
    /// (bbox corners stay transparent).
    pub fn clip_with_rule(&mut self, rule: FillRule) {
        let polygons = path_polygons(&self.path);
        if polygons.iter().all(|p| p.len() < 3) {
            return;
        }
        let w = self.canvas.width();
        let h = self.canvas.height();
        let mut scratch = Canvas::new(w, h);
        let refs: Vec<&[(i32, i32)]> = polygons.iter().map(|p| p.as_slice()).collect();
        scratch.fill_subpaths(&refs, rule, Color::rgba(255, 255, 255, 255));
        let mut mask = vec![0u8; w as usize * h as usize];
        for i in 0..mask.len() {
            let a = scratch.pixels.get(i * 4 + 3).copied().unwrap_or(0);
            mask[i] = a;
        }
        // Intersect with existing mask and bounds.
        if let Some(existing) = &self.clip_mask {
            for i in 0..mask.len() {
                let e = existing.get(i).copied().unwrap_or(0);
                mask[i] = if mask[i] > 0 && e > 0 { 255 } else { 0 };
            }
        }
        if let Some((cx0, cy0, cx1, cy1)) = self.clip_bounds {
            for y in 0..h as i32 {
                for x in 0..w as i32 {
                    if x < cx0 || y < cy0 || x >= cx1 || y >= cy1 {
                        mask[y as usize * w as usize + x as usize] = 0;
                    }
                }
            }
        }
        self.clip_mask = Some(mask);
        // Keep clip_bounds as the (tightened) bbox for host/API compat.
        let mut min_x = i32::MAX;
        let mut min_y = i32::MAX;
        let mut max_x = i32::MIN;
        let mut max_y = i32::MIN;
        for poly in &polygons {
            for &(x, y) in poly {
                min_x = min_x.min(x);
                min_y = min_y.min(y);
                max_x = max_x.max(x);
                max_y = max_y.max(y);
            }
        }
        if min_x != i32::MAX {
            self.intersect_clip(min_x, min_y, max_x, max_y);
        }
    }

    pub fn clip_mask(&self) -> Option<&[u8]> {
        self.clip_mask.as_deref()
    }

    fn intersect_clip(&mut self, x0: i32, y0: i32, x1: i32, y1: i32) {
        let canvas_width = self.canvas.width() as i32;
        let canvas_height = self.canvas.height() as i32;
        let mut x0 = x0.clamp(0, canvas_width);
        let mut y0 = y0.clamp(0, canvas_height);
        let mut x1 = x1.clamp(0, canvas_width);
        let mut y1 = y1.clamp(0, canvas_height);
        if let Some((cx0, cy0, cx1, cy1)) = self.clip_bounds {
            x0 = x0.max(cx0);
            y0 = y0.max(cy0);
            x1 = x1.min(cx1);
            y1 = y1.min(cy1);
        }
        self.clip_bounds = Some((x0, y0, x1.max(x0), y1.max(y0)));
        // Also intersect any raster mask with the new rect bounds.
        if let Some(mask) = &mut self.clip_mask {
            let w = self.canvas.width() as i32;
            let (bx0, by0, bx1, by1) = self.clip_bounds.unwrap();
            for y in 0..self.canvas.height() as i32 {
                for x in 0..w {
                    if x < bx0 || y < by0 || x >= bx1 || y >= by1 {
                        let idx = y as usize * w as usize + x as usize;
                        if let Some(cell) = mask.get_mut(idx) {
                            *cell = 0;
                        }
                    }
                }
            }
        }
    }

    fn apply_clip(&mut self) {
        self.canvas.set_clip_bounds(self.clip_bounds);
        self.canvas.set_clip_mask(self.clip_mask.clone());
        self.canvas.set_composite_op(self.composite);
    }

    /// Set `strokeStyle` from a CSS colour; returns false when unparsed.
    pub fn set_stroke_style(&mut self, value: &str) -> bool {
        match parse_color(value) {
            Some(color) => {
                self.stroke_style = color;
                true
            }
            None => false,
        }
    }

    pub fn set_stroke_color(&mut self, color: Color) {
        self.stroke_style = color;
    }

    pub fn set_line_width(&mut self, width: f64) {
        if width.is_finite() && width > 0.0 {
            self.line_width = width.min(4096.0);
        }
    }

    pub fn set_line_cap(&mut self, value: &str) -> bool {
        let lower = value.trim().to_ascii_lowercase();
        if matches!(lower.as_str(), "butt" | "round" | "square") {
            self.line_cap = lower;
            true
        } else {
            false
        }
    }

    pub fn set_line_join(&mut self, value: &str) -> bool {
        let lower = value.trim().to_ascii_lowercase();
        if matches!(lower.as_str(), "miter" | "round" | "bevel") {
            self.line_join = lower;
            true
        } else {
            false
        }
    }

    pub fn set_miter_limit(&mut self, value: f64) -> bool {
        if value.is_finite() && value > 0.0 {
            self.miter_limit = value;
            true
        } else {
            false
        }
    }

    pub fn set_global_alpha(&mut self, alpha: u8) {
        self.global_alpha = alpha;
    }

    pub fn set_composite_op(&mut self, value: &str) -> bool {
        match CompositeOp::parse(value) {
            Some(op) => {
                self.composite = op;
                true
            }
            None => false,
        }
    }

    pub fn set_shadow_blur(&mut self, value: f64) -> bool {
        if value.is_finite() && value >= 0.0 {
            self.shadow_blur = value;
            true
        } else {
            false
        }
    }

    pub fn set_shadow_color(&mut self, value: &str) -> bool {
        match parse_color(value) {
            Some(color) => {
                self.shadow_color = color;
                true
            }
            None => false,
        }
    }

    pub fn set_shadow_offset_x(&mut self, value: f64) -> bool {
        if value.is_finite() {
            self.shadow_offset_x = value;
            true
        } else {
            false
        }
    }

    pub fn set_shadow_offset_y(&mut self, value: f64) -> bool {
        if value.is_finite() {
            self.shadow_offset_y = value;
            true
        } else {
            false
        }
    }

    /// Set the line dash segments (`setLineDash`). Returns false and leaves
    /// the current dash unchanged when any segment is non-finite or negative.
    /// An odd-length valid list is repeated once to make it even, per the
    /// canvas spec; an empty slice clears the dash.
    pub fn set_line_dash(&mut self, segments: &[f64]) -> bool {
        if segments
            .iter()
            .any(|value| !value.is_finite() || *value < 0.0)
        {
            return false;
        }
        let mut dash = segments.to_vec();
        if dash.len() % 2 == 1 {
            let original = dash.clone();
            dash.extend(original);
        }
        self.dash = dash;
        true
    }

    pub fn line_dash(&self) -> Vec<f64> {
        self.dash.clone()
    }

    /// Set the line dash offset (`lineDashOffset`); non-finite values are
    /// ignored.
    pub fn set_line_dash_offset(&mut self, offset: f64) {
        if offset.is_finite() {
            self.dash_offset = offset;
        }
    }

    pub fn line_dash_offset(&self) -> f64 {
        self.dash_offset
    }

    pub fn font(&self) -> &str {
        &self.font
    }

    pub fn text_align(&self) -> &str {
        &self.text_align
    }

    pub fn text_baseline(&self) -> &str {
        &self.text_baseline
    }

    /// Set the canvas `font` (`<px>px <family>`); returns false when no size
    /// parses. The house bitmap font maps pixels to its 7px glyph scale.
    pub fn set_font(&mut self, value: &str) -> bool {
        let trimmed = value.trim();
        if trimmed.is_empty() {
            return false;
        }
        let lower = trimmed.to_ascii_lowercase();
        let mut scale = None;
        // The family list is whatever follows the size token in the
        // original string (`20px/1.5 'My Font', sans-serif`); track byte
        // offsets while scanning tokens like the size parser below.
        let mut families = String::new();
        let mut cursor = 0usize;
        for token in trimmed.split_whitespace() {
            let start = cursor + trimmed[cursor..].find(token).unwrap_or(0);
            let token_lower = token.to_ascii_lowercase();
            let size_part = token_lower.split('/').next().unwrap_or(&token_lower);
            let pixels = if let Some(px) = size_part.strip_suffix("px") {
                px.trim().parse::<f32>().ok()
            } else if let Some(pt) = size_part.strip_suffix("pt") {
                pt.trim().parse::<f32>().ok().map(|pt| pt * 96.0 / 72.0)
            } else {
                None
            };
            if let Some(px) = pixels {
                if px.is_finite() && px > 0.0 {
                    scale = Some(((px / GLYPH_HEIGHT as f32).round() as i32).clamp(1, 64));
                    families = trimmed[start + token.len()..].trim().to_string();
                    break;
                }
            }
            cursor = start + token.len();
        }
        let Some(scale) = scale else {
            return false;
        };
        self.font_scale = scale;
        self.font_family = if lower.contains("mono") {
            FontFamily::Mono
        } else {
            FontFamily::Proportional
        };
        self.font_families = if families.is_empty() {
            trimmed.to_string()
        } else {
            families
        };
        // Resolve real faces through the same catalog DOM text uses; the
        // bitmap font remains the fallback when no family list loads.
        self.font_stack_override = stack_for_family(&self.font_families);
        self.font = lower;
        true
    }

    pub fn set_text_align(&mut self, value: &str) -> bool {
        let lower = value.trim().to_ascii_lowercase();
        if matches!(lower.as_str(), "start" | "left" | "center" | "right" | "end") {
            self.text_align = lower;
            true
        } else {
            false
        }
    }

    pub fn set_text_baseline(&mut self, value: &str) -> bool {
        let lower = value.trim().to_ascii_lowercase();
        if matches!(
            lower.as_str(),
            "alphabetic" | "top" | "middle" | "bottom" | "hanging" | "ideographic"
        ) {
            self.text_baseline = lower;
            true
        } else {
            false
        }
    }

    fn text_style(&self) -> TextStyle {
        let style = match self.font_family {
            FontFamily::Mono => TextStyle::mono(self.font_scale),
            FontFamily::Proportional => TextStyle::proportional(self.font_scale),
        };
        style.with_align(TextAlign::Left)
    }

    /// Measure `text` under the current `font` in device pixels.
    pub fn measure_text(&self, text: &str) -> i32 {
        if let Some(stack) = &self.font_stack_override {
            return stack_text_width(stack, text, self.font_scale);
        }
        text_size_styled(text, &self.text_style()).0
    }

    /// `(width, height)` of `text` under the current font: the resolved
    /// real-face stack's advances when one loaded, else bitmap metrics.
    fn text_dimensions(&self, text: &str) -> (i32, i32) {
        if let Some(stack) = &self.font_stack_override {
            return (
                stack_text_width(stack, text, self.font_scale),
                self.font_scale * GLYPH_HEIGHT,
            );
        }
        text_size_styled(text, &self.text_style())
    }

    fn text_origin(&self, text: &str, x: i32, y: i32) -> Option<(TextStyle, i32, i32, i32, i32)> {
        if text.is_empty() {
            return None;
        }
        let style = self.text_style();
        let (width, height) = self.text_dimensions(text);
        if width <= 0 || height <= 0 {
            return None;
        }
        let origin_x = match self.text_align.as_str() {
            "center" => x - width / 2,
            "right" | "end" => x - width,
            _ => x,
        };
        let origin_y = match self.text_baseline.as_str() {
            "top" | "hanging" => y,
            "middle" => y - height / 2,
            _ => y - height,
        };
        let (dx, dy) = self.transform.apply(origin_x as f64, origin_y as f64);
        Some((
            style,
            dx.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32,
            dy.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32,
            width,
            height,
        ))
    }

    /// `fillText`: paint `text` with the current fill style, alignment,
    /// baseline and transform.
    pub fn fill_text(&mut self, text: &str, x: i32, y: i32) {
        let Some((style, left, top, width, height)) = self.text_origin(text, x, y) else {
            return;
        };
        let bounds = Rect::new(left, top, width.max(1), height.max(1));
        let color = self.applied(self.fill_style);
        // Real-face path: rasterize through the resolved FontStack (the
        // same helper DOM text paints with) and composite under the clip.
        if let Some(stack) = self.font_stack_override.clone() {
            if let Some(image) =
                raster_text_image(&stack, width, height, text, self.font_scale, color)
            {
                self.apply_clip();
                for py in 0..image.height as i32 {
                    for px in 0..image.width as i32 {
                        let pixel =
                            image.pixels[(py as usize) * (image.width as usize) + px as usize];
                        if pixel.a > 0 {
                            self.canvas.fill_rect(left + px, top + py, 1, 1, pixel);
                        }
                    }
                }
                return;
            }
        }
        self.apply_clip();
        draw_text_styled(&mut self.canvas, bounds, text, &style, color);
    }

    /// `strokeText`: outline `text` with the current stroke style.
    pub fn stroke_text(&mut self, text: &str, x: i32, y: i32) {
        let Some((style, left, top, width, height)) = self.text_origin(text, x, y) else {
            return;
        };
        let mut mask = Canvas::new(width as u32, height as u32);
        let rastered = self.font_stack_override.clone().and_then(|stack| {
            raster_text_image(&stack, width, height, text, self.font_scale, Color::WHITE)
        });
        match &rastered {
            Some(image) => mask = Canvas::from_image_data(image),
            None => draw_text_styled(
                &mut mask,
                Rect::new(0, 0, width, height),
                text,
                &style,
                Color::WHITE,
            ),
        }
        let color = self.applied(self.stroke_style);
        if color.a == 0 {
            return;
        }
        self.apply_clip();
        let filled = |px: i32, py: i32| -> bool {
            if px < 0 || py < 0 || px >= width || py >= height {
                return false;
            }
            mask.pixel(px as u32, py as u32)
                .map(|pixel| pixel.a > 0)
                .unwrap_or(false)
        };
        for py in 0..height {
            for px in 0..width {
                if !filled(px, py) {
                    continue;
                }
                let boundary = !filled(px - 1, py)
                    || !filled(px + 1, py)
                    || !filled(px, py - 1)
                    || !filled(px, py + 1);
                if boundary {
                    self.canvas.fill_rect(left + px, top + py, 1, 1, color);
                }
            }
        }
    }

    /// `getImageData`: read a rectangular RGBA region.
    pub fn get_image_data(&self, x: i32, y: i32, width: i32, height: i32) -> ImageData {
        self.canvas.image_region(x, y, width, height)
    }

    /// `putImageData`: replace a rectangular pixel region.
    pub fn put_image_data(&mut self, x: i32, y: i32, image: &ImageData) {
        self.canvas
            .put_image_region(x, y, image.width, image.height, &image.pixels);
    }

    /// `drawImage` from another canvas: copy a source rectangle into a
    /// destination rectangle, scaling by nearest neighbour and applying the
    /// current clip, transform box and global alpha.
    pub fn draw_canvas(
        &mut self,
        source: &Canvas,
        sx: i32,
        sy: i32,
        sw: i32,
        sh: i32,
        dx: i32,
        dy: i32,
        dw: i32,
        dh: i32,
    ) {
        if sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0 {
            return;
        }
        let corners = self.transformed_rect(dx, dy, dw, dh);
        let min_x = corners.iter().map(|point| point.0).min().unwrap_or(0);
        let max_x = corners.iter().map(|point| point.0).max().unwrap_or(0);
        let min_y = corners.iter().map(|point| point.1).min().unwrap_or(0);
        let max_y = corners.iter().map(|point| point.1).max().unwrap_or(0);
        let width = (max_x - min_x).max(1);
        let height = (max_y - min_y).max(1);
        let source_width = source.width() as i32;
        let source_height = source.height() as i32;
        let alpha = self.global_alpha;
        self.apply_clip();
        // Clip the destination once and write the pixels directly instead of
        // going through fill_rect per pixel (bounds, clip and closure per
        // pixel): the screensaver's 3D view blits ~100 scaled sprites a frame.
        let (x0, y0, x1, y1) = match self.canvas.clip {
            Some((cx0, cy0, cx1, cy1)) => (
                min_x.max(cx0),
                min_y.max(cy0),
                (min_x + width).min(cx1),
                (min_y + height).min(cy1),
            ),
            None => (min_x, min_y, min_x + width, min_y + height),
        };
        let x0 = x0.max(0);
        let y0 = y0.max(0);
        let x1 = x1.min(self.canvas.width as i32);
        let y1 = y1.min(self.canvas.height as i32);
        if x1 <= x0 || y1 <= y0 {
            return;
        }
        let source_pixels = source.pixels();
        let clip_mask = self.canvas.clip_mask.take();
        let composite = self.canvas.composite;
        let dst_width = self.canvas.width as usize;
        let opaque_over = matches!(composite, CompositeOp::SourceOver);
        // Nearest-neighbour source columns do not change between rows:
        // precompute them once instead of dividing per pixel (job 00001150:
        // the screensaver blits ~100 scaled sprites a frame).
        let columns: Vec<Option<usize>> = (x0..x1)
            .map(|px| {
                let u = sx + (px - min_x) * sw / width;
                if u < 0 || u >= source_width {
                    None
                } else {
                    Some(u as usize)
                }
            })
            .collect();
        let source_width = source_width as usize;
        for py in y0..y1 {
            let row = py - min_y;
            let v = sy + row * sh / height;
            if v < 0 || v >= source_height {
                continue;
            }
            let row_base = v as usize * source_width;
            for (offset, source_column) in columns.iter().enumerate() {
                let Some(u) = *source_column else { continue };
                let px = x0 + offset as i32;
                let src_index = (row_base + u) * 4;
                let sa = source_pixels[src_index + 3];
                if sa == 0 {
                    continue;
                }
                let dst_index = py as usize * dst_width + px as usize;
                if let Some(mask) = &clip_mask {
                    if mask.get(dst_index).copied().unwrap_or(0) == 0 {
                        continue;
                    }
                }
                let scaled_a = (sa as u32 * alpha as u32 / 255) as u8;
                if scaled_a == 0 {
                    continue;
                }
                let index = dst_index * 4;
                let sr = source_pixels[src_index];
                let sg = source_pixels[src_index + 1];
                let sb = source_pixels[src_index + 2];
                if scaled_a == 255 && opaque_over {
                    self.canvas.pixels[index] = sr;
                    self.canvas.pixels[index + 1] = sg;
                    self.canvas.pixels[index + 2] = sb;
                    self.canvas.pixels[index + 3] = 255;
                    continue;
                }
                let dst = Color::rgba(
                    self.canvas.pixels[index],
                    self.canvas.pixels[index + 1],
                    self.canvas.pixels[index + 2],
                    self.canvas.pixels[index + 3],
                );
                let out = composite_pixel(composite, dst, Color::rgba(sr, sg, sb, scaled_a));
                self.canvas.pixels[index] = out.r;
                self.canvas.pixels[index + 1] = out.g;
                self.canvas.pixels[index + 2] = out.b;
                self.canvas.pixels[index + 3] = out.a;
            }
        }
        self.canvas.clip_mask = clip_mask;
    }

    /// `drawImage` from a decoded image bitmap, with the same source/dest
    /// scaling, transform, clip and global alpha as `draw_canvas`.
    pub fn draw_image_data(
        &mut self,
        image: &ImageData,
        sx: i32,
        sy: i32,
        sw: i32,
        sh: i32,
        dx: i32,
        dy: i32,
        dw: i32,
        dh: i32,
    ) {
        if sw <= 0 || sh <= 0 || dw <= 0 || dh <= 0 {
            return;
        }
        let corners = self.transformed_rect(dx, dy, dw, dh);
        let min_x = corners.iter().map(|point| point.0).min().unwrap_or(0);
        let max_x = corners.iter().map(|point| point.0).max().unwrap_or(0);
        let min_y = corners.iter().map(|point| point.1).min().unwrap_or(0);
        let max_y = corners.iter().map(|point| point.1).max().unwrap_or(0);
        let width = (max_x - min_x).max(1);
        let height = (max_y - min_y).max(1);
        let source_width = image.width as i32;
        let source_height = image.height as i32;
        let alpha = self.global_alpha;
        self.apply_clip();
        let (x0, y0, x1, y1) = match self.canvas.clip {
            Some((cx0, cy0, cx1, cy1)) => (
                min_x.max(cx0),
                min_y.max(cy0),
                (min_x + width).min(cx1),
                (min_y + height).min(cy1),
            ),
            None => (min_x, min_y, min_x + width, min_y + height),
        };
        let x0 = x0.max(0);
        let y0 = y0.max(0);
        let x1 = x1.min(self.canvas.width as i32);
        let y1 = y1.min(self.canvas.height as i32);
        if x1 <= x0 || y1 <= y0 {
            return;
        }
        let clip_mask = self.canvas.clip_mask.take();
        let composite = self.canvas.composite;
        let opaque_over = matches!(composite, CompositeOp::SourceOver);
        let dst_width = self.canvas.width as usize;
        // Blit straight from the decoded image pixels: the old path copied the
        // whole source image into a temporary Canvas on every drawImage
        // (job 00001150: the screensaver blits ~100 sprites a frame).
        let columns: Vec<Option<usize>> = (x0..x1)
            .map(|px| {
                let u = sx + (px - min_x) * sw / width;
                if u < 0 || u >= source_width {
                    None
                } else {
                    Some(u as usize)
                }
            })
            .collect();
        let source_width = source_width as usize;
        for py in y0..y1 {
            let row = py - min_y;
            let v = sy + row * sh / height;
            if v < 0 || v >= source_height {
                continue;
            }
            let row_base = v as usize * source_width;
            for (offset, source_column) in columns.iter().enumerate() {
                let Some(u) = *source_column else { continue };
                let Some(src) = image.pixels.get(row_base + u) else {
                    continue;
                };
                if src.a == 0 {
                    continue;
                }
                let px = x0 + offset as i32;
                let dst_index = py as usize * dst_width + px as usize;
                if let Some(mask) = &clip_mask {
                    if mask.get(dst_index).copied().unwrap_or(0) == 0 {
                        continue;
                    }
                }
                let scaled_a = (src.a as u32 * alpha as u32 / 255) as u8;
                if scaled_a == 0 {
                    continue;
                }
                let index = dst_index * 4;
                if scaled_a == 255 && opaque_over {
                    self.canvas.pixels[index] = src.r;
                    self.canvas.pixels[index + 1] = src.g;
                    self.canvas.pixels[index + 2] = src.b;
                    self.canvas.pixels[index + 3] = 255;
                    continue;
                }
                let dst = Color::rgba(
                    self.canvas.pixels[index],
                    self.canvas.pixels[index + 1],
                    self.canvas.pixels[index + 2],
                    self.canvas.pixels[index + 3],
                );
                let out = composite_pixel(composite, dst, Color::rgba(src.r, src.g, src.b, scaled_a));
                self.canvas.pixels[index] = out.r;
                self.canvas.pixels[index + 1] = out.g;
                self.canvas.pixels[index + 2] = out.b;
                self.canvas.pixels[index + 3] = out.a;
            }
        }
        self.canvas.clip_mask = clip_mask;
    }

    /// The current transform as `[a, b, c, d, e, f]`.
    pub fn current_transform(&self) -> [f64; 6] {
        [
            self.transform.a,
            self.transform.b,
            self.transform.c,
            self.transform.d,
            self.transform.e,
            self.transform.f,
        ]
    }

    /// `translate(tx, ty)`.
    pub fn translate(&mut self, tx: f64, ty: f64) {
        if tx.is_finite() && ty.is_finite() {
            self.transform = self.transform.multiply(&Affine {
                a: 1.0,
                b: 0.0,
                c: 0.0,
                d: 1.0,
                e: tx,
                f: ty,
            });
        }
    }

    /// `scale(sx, sy)`.
    pub fn scale(&mut self, sx: f64, sy: f64) {
        if sx.is_finite() && sy.is_finite() {
            self.transform = self.transform.multiply(&Affine {
                a: sx,
                b: 0.0,
                c: 0.0,
                d: sy,
                e: 0.0,
                f: 0.0,
            });
        }
    }

    /// `rotate(radians)` clockwise (canvas coordinates).
    pub fn rotate(&mut self, radians: f64) {
        if radians.is_finite() {
            let (sin, cos) = radians.sin_cos();
            self.transform = self.transform.multiply(&Affine {
                a: cos,
                b: sin,
                c: -sin,
                d: cos,
                e: 0.0,
                f: 0.0,
            });
        }
    }

    /// `transform(a, b, c, d, e, f)`: multiply the current transform.
    pub fn transform(&mut self, a: f64, b: f64, c: f64, d: f64, e: f64, f: f64) {
        if [a, b, c, d, e, f].iter().all(|value| value.is_finite()) {
            self.transform = self.transform.multiply(&Affine { a, b, c, d, e, f });
        }
    }

    /// `setTransform(a, b, c, d, e, f)`: replace the current transform.
    pub fn set_transform(&mut self, a: f64, b: f64, c: f64, d: f64, e: f64, f: f64) {
        if [a, b, c, d, e, f].iter().all(|value| value.is_finite()) {
            self.transform = Affine { a, b, c, d, e, f };
        }
    }

    /// `resetTransform()`.
    pub fn reset_transform(&mut self) {
        self.transform = Affine::identity();
    }

    fn point_device(&self, x: i32, y: i32) -> (i32, i32) {
        let (px, py) = self.transform.apply(x as f64, y as f64);
        (
            px.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32,
            py.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32,
        )
    }

    fn push_move_device(&mut self, x: i32, y: i32) {
        self.path.push(PathCommand::MoveTo(x, y));
    }

    fn push_line_device(&mut self, x: i32, y: i32) {
        self.path.push(PathCommand::LineTo(x, y));
    }

    fn transformed_rect(&self, x: i32, y: i32, width: i32, height: i32) -> [(i32, i32); 4] {
        let corners = [
            (x as f64, y as f64),
            ((x + width) as f64, y as f64),
            ((x + width) as f64, (y + height) as f64),
            (x as f64, (y + height) as f64),
        ];
        let mut out = [(0, 0); 4];
        for (index, (cx, cy)) in corners.iter().enumerate() {
            let (px, py) = self.transform.apply(*cx, *cy);
            out[index] = (
                px.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32,
                py.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32,
            );
        }
        out
    }

    /// Save the current style state on the stack.
    pub fn save(&mut self) {
        self.saved.push(Canvas2DState {
            fill_style: self.fill_style,
            fill_gradient: self.fill_gradient.clone(),
            fill_pattern: self.fill_pattern.clone(),
            stroke_style: self.stroke_style,
            line_width: self.line_width,
            line_cap: self.line_cap.clone(),
            line_join: self.line_join.clone(),
            miter_limit: self.miter_limit,
            global_alpha: self.global_alpha,
            composite: self.composite,
            shadow_blur: self.shadow_blur,
            shadow_color: self.shadow_color,
            shadow_offset_x: self.shadow_offset_x,
            shadow_offset_y: self.shadow_offset_y,
            dash: self.dash.clone(),
            dash_offset: self.dash_offset,
            transform: self.transform,
            clip_bounds: self.clip_bounds,
            clip_mask: self.clip_mask.clone(),
            font: self.font.clone(),
            font_scale: self.font_scale,
            font_family: self.font_family,
            font_families: self.font_families.clone(),
            text_align: self.text_align.clone(),
            text_baseline: self.text_baseline.clone(),
        });
    }

    /// Restore the last saved style state; returns false when empty.
    pub fn restore(&mut self) -> bool {
        match self.saved.pop() {
            Some(state) => {
                self.fill_style = state.fill_style;
                self.fill_gradient = state.fill_gradient;
                self.fill_pattern = state.fill_pattern;
                self.stroke_style = state.stroke_style;
                self.line_width = state.line_width;
                self.line_cap = state.line_cap;
                self.line_join = state.line_join;
                self.miter_limit = state.miter_limit;
                self.global_alpha = state.global_alpha;
                self.composite = state.composite;
                self.shadow_blur = state.shadow_blur;
                self.shadow_color = state.shadow_color;
                self.shadow_offset_x = state.shadow_offset_x;
                self.shadow_offset_y = state.shadow_offset_y;
                self.dash = state.dash;
                self.dash_offset = state.dash_offset;
                self.transform = state.transform;
                self.clip_bounds = state.clip_bounds;
                self.clip_mask = state.clip_mask;
                self.font = state.font;
                self.font_scale = state.font_scale;
                self.font_family = state.font_family;
                self.font_families = state.font_families;
                self.font_stack_override = stack_for_family(&self.font_families);
                self.text_align = state.text_align;
                self.text_baseline = state.text_baseline;
                true
            }
            None => false,
        }
    }

    pub fn saved_states(&self) -> usize {
        self.saved.len()
    }

    pub fn clear_rect(&mut self, x: i32, y: i32, width: i32, height: i32) {
        let corners = self.transformed_rect(x, y, width, height);
        let min_x = corners.iter().map(|point| point.0).min().unwrap_or(0);
        let max_x = corners.iter().map(|point| point.0).max().unwrap_or(0);
        let min_y = corners.iter().map(|point| point.1).min().unwrap_or(0);
        let max_y = corners.iter().map(|point| point.1).max().unwrap_or(0);
        self.apply_clip();
        self.canvas.clear_rect(min_x, min_y, max_x - min_x, max_y - min_y);
    }

    pub fn fill_rect(&mut self, x: i32, y: i32, width: i32, height: i32) {
        let corners = self.transformed_rect(x, y, width, height);
        let pattern = self.fill_pattern.clone();
        let gradient = self.fill_gradient.clone();
        let alpha = self.global_alpha;
        self.apply_clip();
        let min_x = corners.iter().map(|point| point.0).min().unwrap_or(0);
        let max_x = corners.iter().map(|point| point.0).max().unwrap_or(0);
        let min_y = corners.iter().map(|point| point.1).min().unwrap_or(0);
        let max_y = corners.iter().map(|point| point.1).max().unwrap_or(0);
        self.paint_rect_shadow(min_x, min_y, max_x, max_y, &corners);
        let inv = self.transform.inverse();
        if let Some(pattern) = pattern {
            let paint = move |px: i32, py: i32| {
                let (ux, uy) = inv
                    .map(|m| m.apply(px as f64 + 0.5, py as f64 + 0.5))
                    .unwrap_or((px as f64 + 0.5, py as f64 + 0.5));
                let mut color = pattern
                    .color_at(ux.floor() as i32, uy.floor() as i32)
                    .unwrap_or(Color::TRANSPARENT);
                color.a = (color.a as u32 * alpha as u32 / 255) as u8;
                color
            };
            if self.transform.is_axis_aligned() {
                self.canvas
                    .fill_rect_paint(min_x, min_y, max_x - min_x, max_y - min_y, paint);
            } else {
                self.canvas.fill_polygon_paint(&corners, paint);
            }
            return;
        }
        if let Some(gradient) = gradient {
            if self.transform.is_axis_aligned()
                && self.transform.a != 0.0
                && self.transform.d != 0.0
            {
                // Axis-aligned transform: sample the gradient directly with no
                // inverse matrix per pixel; linear gradients step the parameter
                // across the row (job 00001150: screensaver sky/ground/vignette).
                gradient.fill_device_rect(
                    &mut self.canvas,
                    min_x,
                    min_y,
                    max_x,
                    max_y,
                    1.0 / self.transform.a,
                    1.0 / self.transform.d,
                    self.transform.e,
                    self.transform.f,
                    alpha,
                );
            } else {
                let paint = move |px: i32, py: i32| {
                    let (ux, uy) = inv
                        .map(|m| m.apply(px as f64 + 0.5, py as f64 + 0.5))
                        .unwrap_or((px as f64 + 0.5, py as f64 + 0.5));
                    let mut color = gradient.color_at_point(ux, uy);
                    color.a = (color.a as u32 * alpha as u32 / 255) as u8;
                    color
                };
                self.canvas.fill_polygon_paint(&corners, paint);
            }
            return;
        }
        let color = self.applied(self.fill_style);
        if self.transform.is_axis_aligned() {
            self.canvas
                .fill_rect(min_x, min_y, max_x - min_x, max_y - min_y, color);
        } else {
            self.canvas.fill_polygon(&corners, color);
        }
    }

    fn shadow_enabled(&self) -> bool {
        self.shadow_color.a > 0
    }

    fn shadow_paint_color(&self) -> Color {
        let alpha = self.shadow_color.a as u32 * self.global_alpha as u32 / 255;
        let alpha = if self.shadow_blur > 0.0 { alpha / 2 } else { alpha };
        Color::rgba(
            self.shadow_color.r,
            self.shadow_color.g,
            self.shadow_color.b,
            alpha as u8,
        )
    }

    fn paint_rect_shadow(
        &mut self,
        min_x: i32,
        min_y: i32,
        max_x: i32,
        max_y: i32,
        corners: &[(i32, i32); 4],
    ) {
        if !self.shadow_enabled() {
            return;
        }
        let off_x = self.shadow_offset_x.round() as i32;
        let off_y = self.shadow_offset_y.round() as i32;
        let blur = self.shadow_blur.round().max(0.0) as i32;
        let color = self.shadow_paint_color();
        if self.transform.is_axis_aligned() {
            self.canvas.fill_rect(
                min_x + off_x - blur,
                min_y + off_y - blur,
                (max_x - min_x) + blur * 2,
                (max_y - min_y) + blur * 2,
                color,
            );
        } else {
            let shadow: Vec<(i32, i32)> = corners
                .iter()
                .map(|&(x, y)| (x + off_x, y + off_y))
                .collect();
            self.canvas.fill_polygon(&shadow, color);
        }
    }

    pub fn stroke_rect(&mut self, x: i32, y: i32, width: i32, height: i32) {
        let color = self.applied(self.stroke_style);
        self.apply_clip();
        let corners = self.transformed_rect(x, y, width, height);
        if self.transform.is_axis_aligned() {
            let min_x = corners.iter().map(|point| point.0).min().unwrap_or(0);
            let max_x = corners.iter().map(|point| point.0).max().unwrap_or(0);
            let min_y = corners.iter().map(|point| point.1).min().unwrap_or(0);
            let max_y = corners.iter().map(|point| point.1).max().unwrap_or(0);
            self.canvas.stroke_rect(
                min_x,
                min_y,
                max_x - min_x,
                max_y - min_y,
                color,
                self.device_line_width(),
            );
        } else {
            for index in 0..4 {
                let from = corners[index];
                let to = corners[(index + 1) % 4];
                self.canvas.stroke_line(
                    from.0,
                    from.1,
                    to.0,
                    to.1,
                    color,
                    self.device_line_width(),
                );
            }
        }
    }

    pub fn begin_path(&mut self) {
        self.path.clear();
    }

    pub fn move_to(&mut self, x: i32, y: i32) {
        let (x, y) = self.point_device(x, y);
        self.push_move_device(x, y);
    }

    pub fn line_to(&mut self, x: i32, y: i32) {
        let (x, y) = self.point_device(x, y);
        self.push_line_device(x, y);
    }

    /// Close the current subpath.
    pub fn close_path(&mut self) {
        self.path.push(PathCommand::ClosePath);
    }

    /// Add a rectangle subpath.
    pub fn rect(&mut self, x: i32, y: i32, width: i32, height: i32) {
        if width <= 0 || height <= 0 {
            return;
        }
        let corners = self.transformed_rect(x, y, width, height);
        self.push_move_device(corners[0].0, corners[0].1);
        self.push_line_device(corners[1].0, corners[1].1);
        self.push_line_device(corners[2].0, corners[2].1);
        self.push_line_device(corners[3].0, corners[3].1);
        self.close_path();
    }

    /// Add a rounded rectangle subpath (`roundRect`). `radii` holds 1 or 4
    /// radii (top-left, top-right, bottom-right, bottom-left).
    pub fn round_rect(&mut self, x: i32, y: i32, width: i32, height: i32, radii: &[f64]) {
        if width <= 0 || height <= 0 {
            return;
        }
        let pick = |index: usize| -> f64 {
            let value = match radii.len() {
                1 => radii[0],
                4 => radii[index],
                _ => 0.0,
            };
            if value.is_finite() {
                value.max(0.0)
            } else {
                0.0
            }
        };
        let max_r = (width.min(height) as f64) / 2.0;
        let tl = pick(0).min(max_r);
        let tr = pick(1).min(max_r);
        let br = pick(2).min(max_r);
        let bl = pick(3).min(max_r);
        let mut local: Vec<(f64, f64)> = Vec::new();
        let push_point = |px: f64, py: f64, out: &mut Vec<(f64, f64)>| {
            if out.last().map(|&(lx, ly)| (lx - px).abs() > 1e-6 || (ly - py).abs() > 1e-6).unwrap_or(true) {
                out.push((px, py));
            }
        };
        push_point(x as f64 + tl, y as f64, &mut local);
        push_point(x as f64 + width as f64 - tr, y as f64, &mut local);
        let arc = |cx: f64, cy: f64, r: f64, start: f64, end: f64, out: &mut Vec<(f64, f64)>| {
            if r <= 0.0 {
                return;
            }
            let steps = 8;
            for step in 0..=steps {
                let angle = start + (end - start) * step as f64 / steps as f64;
                out.push((cx + r * angle.cos(), cy + r * angle.sin()));
            }
        };
        arc(x as f64 + width as f64 - tr, y as f64 + tr, tr, -std::f64::consts::FRAC_PI_2, 0.0, &mut local);
        push_point(x as f64 + width as f64, y as f64 + height as f64 - br, &mut local);
        arc(x as f64 + width as f64 - br, y as f64 + height as f64 - br, br, 0.0, std::f64::consts::FRAC_PI_2, &mut local);
        push_point(x as f64 + bl, y as f64 + height as f64, &mut local);
        arc(x as f64 + bl, y as f64 + height as f64 - bl, bl, std::f64::consts::FRAC_PI_2, std::f64::consts::PI, &mut local);
        push_point(x as f64, y as f64 + tl, &mut local);
        arc(x as f64 + tl, y as f64 + tl, tl, std::f64::consts::PI, std::f64::consts::PI * 1.5, &mut local);
        if local.is_empty() {
            return;
        }
        let first = self.transform.apply(local[0].0, local[0].1);
        self.push_move_device(first.0.round() as i32, first.1.round() as i32);
        for point in local.iter().skip(1) {
            let (px, py) = self.transform.apply(point.0, point.1);
            self.push_line_device(px.round() as i32, py.round() as i32);
        }
        self.close_path();
    }

    fn current_point(&self) -> Option<(i32, i32)> {
        for command in self.path.iter().rev() {
            match *command {
                PathCommand::MoveTo(x, y) | PathCommand::LineTo(x, y) => return Some((x, y)),
                PathCommand::ClosePath => continue,
            }
        }
        None
    }

    fn ensure_subpath_device(&mut self, start: (i32, i32)) -> (i32, i32) {
        match self.current_point() {
            Some(point) => point,
            None => {
                self.push_move_device(start.0, start.1);
                start
            }
        }
    }

    /// Append a quadratic Bezier curve (flattened into line segments).
    pub fn quadratic_curve_to(&mut self, cx: i32, cy: i32, x: i32, y: i32) {
        let (cx, cy) = self.point_device(cx, cy);
        let (x, y) = self.point_device(x, y);
        let start = self.transform.apply(0.0, 0.0);
        let start = (
            start.0.round() as i32,
            start.1.round() as i32,
        );
        let (x0, y0) = self.ensure_subpath_device(start);
        let steps = 16;
        for step in 1..=steps {
            let t = step as f64 / steps as f64;
            let mt = 1.0 - t;
            let px = mt * mt * x0 as f64 + 2.0 * mt * t * cx as f64 + t * t * x as f64;
            let py = mt * mt * y0 as f64 + 2.0 * mt * t * cy as f64 + t * t * y as f64;
            self.push_line_device(px.round() as i32, py.round() as i32);
        }
    }

    /// Append a cubic Bezier curve (flattened into line segments).
    pub fn bezier_curve_to(
        &mut self,
        cx1: i32,
        cy1: i32,
        cx2: i32,
        cy2: i32,
        x: i32,
        y: i32,
    ) {
        let (cx1, cy1) = self.point_device(cx1, cy1);
        let (cx2, cy2) = self.point_device(cx2, cy2);
        let (x, y) = self.point_device(x, y);
        let start = self.transform.apply(0.0, 0.0);
        let start = (
            start.0.round() as i32,
            start.1.round() as i32,
        );
        let (x0, y0) = self.ensure_subpath_device(start);
        let steps = 24;
        for step in 1..=steps {
            let t = step as f64 / steps as f64;
            let mt = 1.0 - t;
            let px = mt * mt * mt * x0 as f64
                + 3.0 * mt * mt * t * cx1 as f64
                + 3.0 * mt * t * t * cx2 as f64
                + t * t * t * x as f64;
            let py = mt * mt * mt * y0 as f64
                + 3.0 * mt * mt * t * cy1 as f64
                + 3.0 * mt * t * t * cy2 as f64
                + t * t * t * y as f64;
            self.push_line_device(px.round() as i32, py.round() as i32);
        }
    }

    /// Append a circular arc, connecting from the current point like canvas.
    pub fn arc(
        &mut self,
        cx: f64,
        cy: f64,
        radius: f64,
        start_angle: f64,
        end_angle: f64,
        anticlockwise: bool,
    ) {
        if !cx.is_finite()
            || !cy.is_finite()
            || !radius.is_finite()
            || !start_angle.is_finite()
            || !end_angle.is_finite()
            || radius <= 0.0
        {
            return;
        }
        let tau = std::f64::consts::TAU;
        let mut delta = end_angle - start_angle;
        if delta.abs() < 1e-9 {
            delta = if anticlockwise { -tau } else { tau };
        } else if anticlockwise {
            while delta > 0.0 {
                delta -= tau;
            }
        } else {
            while delta < 0.0 {
                delta += tau;
            }
        }
        let local_start = (
            cx + radius * start_angle.cos(),
            cy + radius * start_angle.sin(),
        );
        let (start_x, start_y) = self.transform.apply(local_start.0, local_start.1);
        let start_x = start_x.round() as i32;
        let start_y = start_y.round() as i32;
        if self.current_point().is_none() {
            self.push_move_device(start_x, start_y);
        } else {
            self.push_line_device(start_x, start_y);
        }
        let segments = ((delta.abs() / (std::f64::consts::PI / 24.0)).ceil() as usize)
            .clamp(2, 256);
        for step in 1..=segments {
            let angle = start_angle + delta * step as f64 / segments as f64;
            let (px, py) = self
                .transform
                .apply(cx + radius * angle.cos(), cy + radius * angle.sin());
            self.push_line_device(px.round() as i32, py.round() as i32);
        }
    }

    /// Append an elliptical arc (optionally rotated), connecting from the
    /// current point like `arc`.
    pub fn ellipse(
        &mut self,
        cx: f64,
        cy: f64,
        rx: f64,
        ry: f64,
        rotation: f64,
        start_angle: f64,
        end_angle: f64,
        anticlockwise: bool,
    ) {
        if !cx.is_finite()
            || !cy.is_finite()
            || !rx.is_finite()
            || !ry.is_finite()
            || !rotation.is_finite()
            || !start_angle.is_finite()
            || !end_angle.is_finite()
            || rx <= 0.0
            || ry <= 0.0
        {
            return;
        }
        let tau = std::f64::consts::TAU;
        let mut delta = end_angle - start_angle;
        if delta.abs() < 1e-9 {
            delta = if anticlockwise { -tau } else { tau };
        } else if anticlockwise {
            while delta > 0.0 {
                delta -= tau;
            }
        } else {
            while delta < 0.0 {
                delta += tau;
            }
        }
        let transform = self.transform;
        let point = |angle: f64| {
            let local_x = rx * angle.cos();
            let local_y = ry * angle.sin();
            let x = cx + local_x * rotation.cos() - local_y * rotation.sin();
            let y = cy + local_x * rotation.sin() + local_y * rotation.cos();
            transform.apply(x, y)
        };
        let (start_x, start_y) = point(start_angle);
        let start_x = start_x.round() as i32;
        let start_y = start_y.round() as i32;
        if self.current_point().is_none() {
            self.push_move_device(start_x, start_y);
        } else {
            self.push_line_device(start_x, start_y);
        }
        let segments = ((delta.abs() / (std::f64::consts::PI / 24.0)).ceil() as usize)
            .clamp(2, 256);
        for step in 1..=segments {
            let angle = start_angle + delta * step as f64 / segments as f64;
            let (px, py) = point(angle);
            self.push_line_device(px.round() as i32, py.round() as i32);
        }
    }

    /// Fill the current path (open subpaths close implicitly).
    pub fn fill(&mut self) {
        self.fill_with_rule(FillRule::Nonzero);
    }

    /// Fill the current path honouring `rule` across all subpaths.
    pub fn fill_with_rule(&mut self, rule: FillRule) {
        self.apply_clip();
        let polygons = path_polygons(&self.path);
        let poly_refs: Vec<&[(i32, i32)]> = polygons.iter().map(|p| p.as_slice()).collect();
        if self.shadow_enabled() {
            let color = self.shadow_paint_color();
            let off_x = self.shadow_offset_x.round() as i32;
            let off_y = self.shadow_offset_y.round() as i32;
            let blur = self.shadow_blur.round().max(0.0) as i32;
            for polygon in &polygons {
                if polygon.len() < 3 {
                    continue;
                }
                let shadow: Vec<(i32, i32)> = polygon
                    .iter()
                    .map(|&(x, y)| (x + off_x, y + off_y))
                    .collect();
                if blur > 0 {
                    let min_x = shadow.iter().map(|p| p.0).min().unwrap_or(0) - blur;
                    let max_x = shadow.iter().map(|p| p.0).max().unwrap_or(0) + blur;
                    let min_y = shadow.iter().map(|p| p.1).min().unwrap_or(0) - blur;
                    let max_y = shadow.iter().map(|p| p.1).max().unwrap_or(0) + blur;
                    self.canvas
                        .fill_rect(min_x, min_y, max_x - min_x, max_y - min_y, color);
                } else {
                    self.canvas.fill_subpaths(&[&shadow], rule, color);
                }
            }
        }
        let alpha = self.global_alpha;
        let inv = self.transform.inverse();
        if let Some(pattern) = self.fill_pattern.clone() {
            let paint = move |px: i32, py: i32| {
                let (ux, uy) = inv
                    .map(|m| m.apply(px as f64 + 0.5, py as f64 + 0.5))
                    .unwrap_or((px as f64 + 0.5, py as f64 + 0.5));
                let mut color = pattern
                    .color_at(ux.floor() as i32, uy.floor() as i32)
                    .unwrap_or(Color::TRANSPARENT);
                color.a = (color.a as u32 * alpha as u32 / 255) as u8;
                color
            };
            self.canvas.fill_subpaths_paint(&poly_refs, rule, paint);
            return;
        }
        if let Some(gradient) = self.fill_gradient.clone() {
            if self.transform.is_axis_aligned()
                && self.transform.a != 0.0
                && self.transform.d != 0.0
            {
                let inv_a = 1.0 / self.transform.a;
                let inv_d = 1.0 / self.transform.d;
                let e = self.transform.e;
                let f = self.transform.f;
                let paint = move |px: i32, py: i32| {
                    let ux = (px as f64 + 0.5 - e) * inv_a;
                    let uy = (py as f64 + 0.5 - f) * inv_d;
                    let mut color = gradient.color_at_point(ux, uy);
                    color.a = (color.a as u32 * alpha as u32 / 255) as u8;
                    color
                };
                self.canvas.fill_subpaths_paint(&poly_refs, rule, paint);
            } else {
                let paint = move |px: i32, py: i32| {
                    let (ux, uy) = inv
                        .map(|m| m.apply(px as f64 + 0.5, py as f64 + 0.5))
                        .unwrap_or((px as f64 + 0.5, py as f64 + 0.5));
                    let mut color = gradient.color_at_point(ux, uy);
                    color.a = (color.a as u32 * alpha as u32 / 255) as u8;
                    color
                };
                self.canvas.fill_subpaths_paint(&poly_refs, rule, paint);
            }
            return;
        }
        let color = self.applied(self.fill_style);
        self.canvas.fill_subpaths(&poly_refs, rule, color);
    }

    fn stroke_round_at(&mut self, x: i32, y: i32, color: Color) {
        let radius = (self.device_line_width_f() / 2.0).max(0.5);
        let mut points = Vec::new();
        let steps = 12;
        for index in 0..steps {
            let angle = index as f64 * std::f64::consts::TAU / steps as f64;
            points.push((
                x + (radius * angle.cos()).round() as i32,
                y + (radius * angle.sin()).round() as i32,
            ));
        }
        self.canvas.fill_polygon(&points, color);
    }

    /// Stroke the current path.
    pub fn stroke(&mut self) {
        let color = self.applied(self.stroke_style);
        self.apply_clip();
        let mut subpaths: Vec<(Vec<(i32, i32)>, bool)> = Vec::new();
        let mut current: Vec<(i32, i32)> = Vec::new();
        let mut closed = false;
        for command in &self.path {
            match *command {
                PathCommand::MoveTo(x, y) => {
                    if !current.is_empty() {
                        subpaths.push((std::mem::take(&mut current), closed));
                    }
                    current.push((x, y));
                    closed = false;
                }
                PathCommand::LineTo(x, y) => {
                    current.push((x, y));
                }
                PathCommand::ClosePath => {
                    if let Some(first) = current.first().copied() {
                        current.push(first);
                    }
                    subpaths.push((std::mem::take(&mut current), true));
                }
            }
        }
        if !current.is_empty() {
            subpaths.push((current, closed));
        }
        let dev_w = self.device_line_width();
        let scale = self.transform.uniform_scale();
        let dash_dev: Vec<f64> = self.dash.iter().map(|d| (d * scale).max(0.0)).collect();
        let dash_off_dev = self.dash_offset * scale;
        for (points, is_closed) in subpaths {
            if dash_dev.is_empty() || dash_dev.iter().all(|d| *d <= 0.0) {
                for pair in points.windows(2) {
                    self.canvas
                        .stroke_line(pair[0].0, pair[0].1, pair[1].0, pair[1].1, color, dev_w);
                }
            } else {
                let total: f64 = dash_dev.iter().sum();
                let mut dist = 0.0f64; // along this subpath, device px
                for pair in points.windows(2) {
                    let (x0, y0) = (pair[0].0 as f64, pair[0].1 as f64);
                    let (x1, y1) = (pair[1].0 as f64, pair[1].1 as f64);
                    let seg_len = ((x1 - x0).powi(2) + (y1 - y0).powi(2)).sqrt();
                    if seg_len <= 0.0 {
                        continue;
                    }
                    let mut s = 0.0f64;
                    while s < seg_len - 1e-9 {
                        // position within dash cycle
                        let pos = (dist + s + dash_off_dev).rem_euclid(total);
                        let mut acc = 0.0f64;
                        let mut idx = 0usize;
                        for (i, d) in dash_dev.iter().enumerate() {
                            if pos < acc + *d {
                                idx = i;
                                acc += *d; // acc now = end of current dash
                                break;
                            }
                            acc += *d;
                            idx = i;
                        }
                        let on = idx % 2 == 0;
                        let to_boundary = (acc - pos).max(0.0);
                        let step = to_boundary.min(seg_len - s);
                        let next = if step <= 1e-9 { seg_len - s } else { step };
                        if on && next > 0.0 {
                            let t0 = s / seg_len;
                            let t1 = (s + next) / seg_len;
                            self.canvas.stroke_line(
                                (x0 + (x1 - x0) * t0).round() as i32,
                                (y0 + (y1 - y0) * t0).round() as i32,
                                (x0 + (x1 - x0) * t1).round() as i32,
                                (y0 + (y1 - y0) * t1).round() as i32,
                                color,
                                dev_w,
                            );
                        }
                        s += next;
                    }
                    dist += seg_len;
                }
            }
            if self.line_join == "round" {
                let start = if is_closed { 1 } else { 1 };
                let end = if is_closed {
                    points.len().saturating_sub(1)
                } else {
                    points.len().saturating_sub(1)
                };
                for index in start..end {
                    let (x, y) = points[index];
                    self.stroke_round_at(x, y, color);
                }
            }
            if !is_closed && self.line_cap != "butt" {
                let cap_points: Vec<(i32, i32)> = match (points.first(), points.last()) {
                    (Some(first), Some(last)) if first != last => vec![*first, *last],
                    _ => Vec::new(),
                };
                for (x, y) in cap_points {
                    if self.line_cap == "round" {
                        self.stroke_round_at(x, y, color);
                    } else {
                        let radius = (dev_w / 2).max(1);
                        self.canvas.fill_rect(
                            x - radius,
                            y - radius,
                            radius * 2 + 1,
                            radius * 2 + 1,
                            color,
                        );
                    }
                }
            }
        }
    }

    fn applied(&self, color: Color) -> Color {
        let alpha = color.a as u32 * self.global_alpha as u32 / 255;
        Color::rgba(color.r, color.g, color.b, alpha as u8)
    }
}

fn path_polygons(commands: &[PathCommand]) -> Vec<Vec<(i32, i32)>> {
    let mut polygons = Vec::new();
    let mut current: Vec<(i32, i32)> = Vec::new();
    let mut start: Option<(i32, i32)> = None;
    for command in commands {
        match *command {
            PathCommand::MoveTo(x, y) => {
                if current.len() >= 3 {
                    polygons.push(std::mem::take(&mut current));
                } else {
                    current.clear();
                }
                current.push((x, y));
                start = Some((x, y));
            }
            PathCommand::LineTo(x, y) => {
                if current.is_empty() {
                    start = Some((x, y));
                }
                current.push((x, y));
            }
            PathCommand::ClosePath => {
                if let Some(first) = start {
                    current.push(first);
                }
                if current.len() >= 3 {
                    polygons.push(std::mem::take(&mut current));
                } else {
                    current.clear();
                }
                start = None;
            }
        }
    }
    if current.len() >= 3 {
        polygons.push(current);
    }
    polygons
}

#[derive(Debug)]
struct CanvasHubState {
    next_id: u32,
    contexts: BTreeMap<u32, Canvas2D>,
    next_pattern_id: u32,
    patterns: BTreeMap<u32, Pattern>,
}

impl Default for CanvasHubState {
    fn default() -> CanvasHubState {
        CanvasHubState {
            next_id: 1,
            contexts: BTreeMap::new(),
            next_pattern_id: 1,
            patterns: BTreeMap::new(),
        }
    }
}

/// Per-page 2D canvases with host functions and a synchronous JS shim.
#[derive(Clone, Debug, Default)]
pub struct CanvasHub {
    inner: Arc<Mutex<CanvasHubState>>,
    dirty: Arc<AtomicBool>,
    generation: Arc<AtomicU64>,
}

impl CanvasHub {
    pub fn new() -> CanvasHub {
        CanvasHub::default()
    }

    fn lock(&self) -> MutexGuard<'_, CanvasHubState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn create(&self, width: u32, height: u32) -> u32 {
        let width = width.clamp(1, 4096);
        let height = height.clamp(1, 4096);
        let mut state = self.lock();
        let id = state.next_id.max(1);
        state.next_id = id.wrapping_add(1).max(1);
        state.contexts.insert(id, Canvas2D::new(width, height));
        self.mark_dirty();
        id
    }

    /// True after any canvas write since the last pump/present.
    pub fn is_dirty(&self) -> bool {
        self.dirty.load(Ordering::Relaxed)
    }

    /// Monotonic counter bumped by every canvas write (create, resize, remove,
    /// draw); a retained host uses it to refresh only canvases that moved.
    pub fn generation(&self) -> u64 {
        self.generation.load(Ordering::Relaxed)
    }

    /// Read and clear the canvas dirty flag.
    pub fn take_dirty(&self) -> bool {
        self.dirty.swap(false, Ordering::Relaxed)
    }

    fn mark_dirty(&self) {
        self.dirty.store(true, Ordering::Relaxed);
        self.generation.fetch_add(1, Ordering::Relaxed);
    }

    pub fn context(&self, id: u32) -> Option<Canvas2D> {
        self.lock().contexts.get(&id).cloned()
    }

    /// Resize canvas `id` in place, clearing its pixels like a DOM canvas.
    /// The id stays live so a context already held by page script keeps
    /// drawing into the resized backing store.
    pub fn resize(&self, id: u32, width: u32, height: u32) -> bool {
        let width = width.clamp(1, 4096);
        let height = height.clamp(1, 4096);
        let mut state = self.lock();
        if let Some(slot) = state.contexts.get_mut(&id) {
            *slot = Canvas2D::new(width, height);
            self.mark_dirty();
            true
        } else {
            false
        }
    }

    pub fn remove(&self, id: u32) -> bool {
        let removed = self.lock().contexts.remove(&id).is_some();
        if removed {
            self.mark_dirty();
        }
        removed
    }

    /// The scene node for canvas `id` scaled into `bounds`, if live.
    pub fn scene_node(&self, id: u32, bounds: Rect) -> Option<Node> {
        self.lock()
            .contexts
            .get(&id)
            .map(|context| context.canvas().scene_node(bounds))
    }

    /// The scene node and its shared image buffer for canvas `id` scaled into
    /// `bounds`, if live.
    pub fn scene_node_shared(&self, id: u32, bounds: Rect) -> Option<(Node, Arc<ImageData>)> {
        self.lock()
            .contexts
            .get(&id)
            .map(|context| context.canvas().scene_node_shared(bounds))
    }

    /// Insert canvas `id` into `scene` at `bounds`; returns the node id.
    pub fn present(
        &self,
        id: u32,
        bounds: Rect,
        scene: &mut Scene,
    ) -> Result<NodeId, JsError> {
        let node = self
            .scene_node(id, bounds)
            .ok_or_else(|| JsError::new(format!("unknown canvas id {id}")))?;
        Ok(scene.insert(node))
    }

    /// Composite canvas `source` onto canvas `dest` (`drawImage`).
    pub fn draw_canvas(
        &self,
        dest: u32,
        source: u32,
        sx: i32,
        sy: i32,
        sw: i32,
        sh: i32,
        dx: i32,
        dy: i32,
        dw: i32,
        dh: i32,
    ) -> Result<(), JsError> {
        let source_canvas = {
            let state = self.lock();
            state
                .contexts
                .get(&source)
                .map(|context| context.canvas().clone())
        }
        .ok_or_else(|| JsError::new(format!("unknown source canvas id {source}")))?;
        self.with_context(dest, |ctx| {
            ctx.draw_canvas(&source_canvas, sx, sy, sw, sh, dx, dy, dw, dh)
        })
    }

    pub fn draw_image_data(
        &self,
        dest: u32,
        image: &ImageData,
        sx: i32,
        sy: i32,
        sw: i32,
        sh: i32,
        dx: i32,
        dy: i32,
        dw: i32,
        dh: i32,
    ) -> Result<(), JsError> {
        self.with_context(dest, |ctx| {
            ctx.draw_image_data(image, sx, sy, sw, sh, dx, dy, dw, dh)
        })
    }

    /// Snapshot a source canvas into a repeating pattern (`createPattern`).
    pub fn create_pattern(&self, source_id: u32, repetition: &str) -> Option<u32> {
        let mut state = self.lock();
        let context = state.contexts.get(&source_id)?;
        let canvas = context.canvas();
        let pixels: Vec<Color> = canvas
            .pixels()
            .chunks_exact(4)
            .map(|chunk| Color::rgba(chunk[0], chunk[1], chunk[2], chunk[3]))
            .collect();
        let width = canvas.width();
        let height = canvas.height();
        let pattern = Pattern::new(width, height, pixels, repetition);
        let id = state.next_pattern_id.max(1);
        state.next_pattern_id = id.wrapping_add(1).max(1);
        state.patterns.insert(id, pattern);
        Some(id)
    }

    pub fn set_fill_pattern(&self, context_id: u32, pattern_id: u32) -> Result<bool, JsError> {
        let pattern = self.lock().patterns.get(&pattern_id).cloned();
        match pattern {
            Some(pattern) => self.with_context(context_id, |ctx| {
                ctx.set_fill_pattern(pattern);
                true
            }),
            None => Ok(false),
        }
    }

    fn with_context<R>(
        &self,
        id: u32,
        f: impl FnOnce(&mut Canvas2D) -> R,
    ) -> Result<R, JsError> {
        let mut state = self.lock();
        let context = state
            .contexts
            .get_mut(&id)
            .ok_or_else(|| JsError::new(format!("unknown canvas id {id}")))?;
        let result = f(context);
        self.mark_dirty();
        Ok(result)
    }

    /// Register the `__jawn_canvas_*` host functions and evaluate
    /// `JAWNOS_CANVAS_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_create",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let width = u32_arg(args.first(), "canvas width")?;
                let height = u32_arg(args.get(1), "canvas height")?;
                Ok(JsValue::Number(hub.create(width, height) as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_fill_style",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let css = string_arg(args.get(1), "canvas fillStyle")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_fill_style(&css))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_stroke_style",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let css = string_arg(args.get(1), "canvas strokeStyle")?;
                Ok(JsValue::Bool(
                    hub.with_context(id, |ctx| ctx.set_stroke_style(&css))?,
                ))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_line_width",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let width = number_arg(args.get(1), "canvas lineWidth")?;
                hub.with_context(id, |ctx| {
                    if width.is_finite() && width > 0.0 {
                        ctx.set_line_width(width.min(4096.0))
                    }
                })?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_global_alpha",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let alpha = i32_arg(args.get(1), "canvas globalAlpha")?.clamp(0, 255) as u8;
                hub.with_context(id, |ctx| ctx.set_global_alpha(alpha))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_line_cap",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = string_arg(args.get(1), "canvas lineCap")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_line_cap(&value))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_line_join",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = string_arg(args.get(1), "canvas lineJoin")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_line_join(&value))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_miter_limit",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = number_arg(args.get(1), "canvas miterLimit")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_miter_limit(value))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_composite",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = string_arg(args.get(1), "canvas globalCompositeOperation")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_composite_op(&value))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_shadow_blur",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = number_arg(args.get(1), "canvas shadowBlur")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_shadow_blur(value))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_shadow_color",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = string_arg(args.get(1), "canvas shadowColor")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_shadow_color(&value))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_shadow_offset_x",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = number_arg(args.get(1), "canvas shadowOffsetX")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_shadow_offset_x(value))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_shadow_offset_y",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = number_arg(args.get(1), "canvas shadowOffsetY")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_shadow_offset_y(value))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_create_pattern",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let source = id_arg(args.first())?;
                let repetition = args
                    .get(1)
                    .and_then(JsValue::as_str)
                    .unwrap_or("repeat")
                    .to_string();
                Ok(JsValue::Number(
                    hub.create_pattern(source, &repetition).unwrap_or(0) as f64,
                ))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_fill_pattern",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let pattern = id_arg(args.get(1))?;
                Ok(JsValue::Bool(hub.set_fill_pattern(id, pattern)?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_round_rect",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let x = i32_arg(args.get(1), "canvas roundRect x")?;
                let y = i32_arg(args.get(2), "canvas roundRect y")?;
                let width = i32_arg(args.get(3), "canvas roundRect width")?;
                let height = i32_arg(args.get(4), "canvas roundRect height")?;
                let raw = args
                    .get(5)
                    .and_then(JsValue::as_str)
                    .unwrap_or("0")
                    .to_string();
                let radii: Vec<f64> = raw
                    .split(',')
                    .filter_map(|part| part.trim().parse::<f64>().ok())
                    .collect();
                hub.with_context(id, |ctx| ctx.round_rect(x, y, width, height, &radii))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_set_line_dash",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let segments = string_arg(args.get(1), "canvas lineDash")?;
                let values: Vec<f64> = segments
                    .split(',')
                    .filter_map(|part| {
                        let trimmed = part.trim();
                        if trimmed.is_empty() {
                            None
                        } else {
                            trimmed.parse::<f64>().ok()
                        }
                    })
                    .collect();
                Ok(JsValue::Bool(
                    hub.with_context(id, |ctx| ctx.set_line_dash(&values))?,
                ))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_set_line_dash_offset",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let offset = match args.get(1) {
                    Some(JsValue::Number(value)) => *value,
                    _ => 0.0,
                };
                hub.with_context(id, |ctx| ctx.set_line_dash_offset(offset))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_font",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let font = string_arg(args.get(1), "canvas font")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_font(&font))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_text_align",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let align = string_arg(args.get(1), "canvas textAlign")?;
                Ok(JsValue::Bool(
                    hub.with_context(id, |ctx| ctx.set_text_align(&align))?,
                ))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_text_baseline",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let baseline = string_arg(args.get(1), "canvas textBaseline")?;
                Ok(JsValue::Bool(
                    hub.with_context(id, |ctx| ctx.set_text_baseline(&baseline))?,
                ))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_fill_text",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let text = string_arg(args.get(1), "canvas fillText text")?;
                let x = i32_arg(args.get(2), "canvas fillText x")?;
                let y = i32_arg(args.get(3), "canvas fillText y")?;
                hub.with_context(id, |ctx| ctx.fill_text(&text, x, y))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_stroke_text",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let text = string_arg(args.get(1), "canvas strokeText text")?;
                let x = i32_arg(args.get(2), "canvas strokeText x")?;
                let y = i32_arg(args.get(3), "canvas strokeText y")?;
                hub.with_context(id, |ctx| ctx.stroke_text(&text, x, y))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_measure_text",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let text = string_arg(args.get(1), "canvas measureText text")?;
                let width = hub.with_context(id, |ctx| ctx.measure_text(&text))?;
                Ok(JsValue::Number(width as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_get_image_data",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let x = i32_arg(args.get(1), "canvas getImageData x")?;
                let y = i32_arg(args.get(2), "canvas getImageData y")?;
                let width = i32_arg(args.get(3), "canvas getImageData width")?;
                let height = i32_arg(args.get(4), "canvas getImageData height")?;
                let image = hub.with_context(id, |ctx| ctx.get_image_data(x, y, width, height))?;
                let mut out = format!("{},{}", image.width, image.height);
                for pixel in &image.pixels {
                    out.push_str(&format!(",{},{},{},{}", pixel.r, pixel.g, pixel.b, pixel.a));
                }
                Ok(JsValue::String(out))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_put_image_data",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let x = i32_arg(args.get(1), "canvas putImageData x")?;
                let y = i32_arg(args.get(2), "canvas putImageData y")?;
                let width = i32_arg(args.get(3), "canvas putImageData width")?.clamp(0, 4096) as u32;
                let height = i32_arg(args.get(4), "canvas putImageData height")?.clamp(0, 4096) as u32;
                let raw = string_arg(args.get(5), "canvas image data")?;
                let mut bytes = Vec::new();
                if !raw.trim().is_empty() {
                    for part in raw.split(',') {
                        let value: i32 = part.trim().parse().map_err(|_| {
                            JsError::new(format!("bad canvas image byte {part:?}"))
                        })?;
                        if !(0..=255).contains(&value) {
                            return Err(JsError::new(format!("canvas image byte out of range {value}")));
                        }
                        bytes.push(value as u8);
                    }
                }
                let needed = (width * height * 4) as usize;
                if bytes.len() < needed {
                    return Err(JsError::new("canvas image data is too short"));
                }
                let pixels: Vec<Color> = bytes
                    .chunks_exact(4)
                    .take((width * height) as usize)
                    .map(|chunk| Color::rgba(chunk[0], chunk[1], chunk[2], chunk[3]))
                    .collect();
                let image = ImageData {
                    width,
                    height,
                    pixels,
                };
                hub.with_context(id, |ctx| ctx.put_image_data(x, y, &image))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_draw_canvas",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let dest = id_arg(args.first())?;
                let source = id_arg(args.get(1))?;
                let sx = i32_arg(args.get(2), "canvas drawImage sx")?;
                let sy = i32_arg(args.get(3), "canvas drawImage sy")?;
                let sw = i32_arg(args.get(4), "canvas drawImage sw")?;
                let sh = i32_arg(args.get(5), "canvas drawImage sh")?;
                let dx = i32_arg(args.get(6), "canvas drawImage dx")?;
                let dy = i32_arg(args.get(7), "canvas drawImage dy")?;
                let dw = i32_arg(args.get(8), "canvas drawImage dw")?;
                let dh = i32_arg(args.get(9), "canvas drawImage dh")?;
                hub.draw_canvas(dest, source, sx, sy, sw, sh, dx, dy, dw, dh)?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_translate",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let tx = number_arg(args.get(1), "canvas translate x")?;
                let ty = number_arg(args.get(2), "canvas translate y")?;
                hub.with_context(id, |ctx| ctx.translate(tx, ty))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_scale",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let sx = number_arg(args.get(1), "canvas scale x")?;
                let sy = number_arg(args.get(2), "canvas scale y")?;
                hub.with_context(id, |ctx| ctx.scale(sx, sy))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_rotate",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let radians = number_arg(args.get(1), "canvas rotate angle")?;
                hub.with_context(id, |ctx| ctx.rotate(radians))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_transform",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let a = number_arg(args.get(1), "canvas transform a")?;
                let b = number_arg(args.get(2), "canvas transform b")?;
                let c = number_arg(args.get(3), "canvas transform c")?;
                let d = number_arg(args.get(4), "canvas transform d")?;
                let e = number_arg(args.get(5), "canvas transform e")?;
                let f = number_arg(args.get(6), "canvas transform f")?;
                hub.with_context(id, |ctx| ctx.transform(a, b, c, d, e, f))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_set_transform",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let a = number_arg(args.get(1), "canvas setTransform a")?;
                let b = number_arg(args.get(2), "canvas setTransform b")?;
                let c = number_arg(args.get(3), "canvas setTransform c")?;
                let d = number_arg(args.get(4), "canvas setTransform d")?;
                let e = number_arg(args.get(5), "canvas setTransform e")?;
                let f = number_arg(args.get(6), "canvas setTransform f")?;
                hub.with_context(id, |ctx| ctx.set_transform(a, b, c, d, e, f))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_reset_transform",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.reset_transform())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_current_transform",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let matrix = hub.with_context(id, |ctx| ctx.current_transform())?;
                Ok(JsValue::String(format!(
                    "[{},{},{},{},{},{}]",
                    matrix[0], matrix[1], matrix[2], matrix[3], matrix[4], matrix[5]
                )))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_fill_rect",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let (x, y, w, h) = rect_args(args)?;
                hub.with_context(id, |ctx| ctx.fill_rect(x, y, w, h))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_clear_rect",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let (x, y, w, h) = rect_args(args)?;
                hub.with_context(id, |ctx| ctx.clear_rect(x, y, w, h))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_stroke_rect",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let (x, y, w, h) = rect_args(args)?;
                hub.with_context(id, |ctx| ctx.stroke_rect(x, y, w, h))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_begin_path",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.begin_path())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_move_to",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let x = i32_arg(args.get(1), "canvas moveTo x")?;
                let y = i32_arg(args.get(2), "canvas moveTo y")?;
                hub.with_context(id, |ctx| ctx.move_to(x, y))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_line_to",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let x = i32_arg(args.get(1), "canvas lineTo x")?;
                let y = i32_arg(args.get(2), "canvas lineTo y")?;
                hub.with_context(id, |ctx| ctx.line_to(x, y))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_close_path",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.close_path())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_fill",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let rule = args
                    .get(1)
                    .and_then(JsValue::as_str)
                    .map(FillRule::parse)
                    .unwrap_or(FillRule::Nonzero);
                hub.with_context(id, |ctx| ctx.fill_with_rule(rule))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_stroke",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.stroke())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_rect",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let (x, y, w, h) = rect_args(args)?;
                hub.with_context(id, |ctx| ctx.rect(x, y, w, h))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_quadratic_curve",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let cx = i32_arg(args.get(1), "canvas control x")?;
                let cy = i32_arg(args.get(2), "canvas control y")?;
                let x = i32_arg(args.get(3), "canvas curve x")?;
                let y = i32_arg(args.get(4), "canvas curve y")?;
                hub.with_context(id, |ctx| ctx.quadratic_curve_to(cx, cy, x, y))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_bezier_curve",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let cx1 = i32_arg(args.get(1), "canvas control x1")?;
                let cy1 = i32_arg(args.get(2), "canvas control y1")?;
                let cx2 = i32_arg(args.get(3), "canvas control x2")?;
                let cy2 = i32_arg(args.get(4), "canvas control y2")?;
                let x = i32_arg(args.get(5), "canvas curve x")?;
                let y = i32_arg(args.get(6), "canvas curve y")?;
                hub.with_context(id, |ctx| ctx.bezier_curve_to(cx1, cy1, cx2, cy2, x, y))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_arc",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let cx = number_arg(args.get(1), "canvas arc cx")?;
                let cy = number_arg(args.get(2), "canvas arc cy")?;
                let radius = number_arg(args.get(3), "canvas arc radius")?;
                let start = number_arg(args.get(4), "canvas arc start")?;
                let end = number_arg(args.get(5), "canvas arc end")?;
                let anticlockwise = args.get(6).and_then(JsValue::as_bool).unwrap_or(false);
                hub.with_context(id, |ctx| ctx.arc(cx, cy, radius, start, end, anticlockwise))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_ellipse",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let cx = number_arg(args.get(1), "canvas ellipse cx")?;
                let cy = number_arg(args.get(2), "canvas ellipse cy")?;
                let rx = number_arg(args.get(3), "canvas ellipse rx")?;
                let ry = number_arg(args.get(4), "canvas ellipse ry")?;
                let rotation = number_arg(args.get(5), "canvas ellipse rotation")?;
                let start = number_arg(args.get(6), "canvas ellipse start")?;
                let end = number_arg(args.get(7), "canvas ellipse end")?;
                let anticlockwise = args.get(8).and_then(JsValue::as_bool).unwrap_or(false);
                hub.with_context(id, |ctx| {
                    ctx.ellipse(cx, cy, rx, ry, rotation, start, end, anticlockwise)
                })?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_fill_linear_gradient",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let x0 = number_arg(args.get(1), "canvas gradient x0")?;
                let y0 = number_arg(args.get(2), "canvas gradient y0")?;
                let x1 = number_arg(args.get(3), "canvas gradient x1")?;
                let y1 = number_arg(args.get(4), "canvas gradient y1")?;
                let stops_text = string_arg(args.get(5), "canvas gradient stops")?;
                let stops = parse_gradient_stops(&stops_text)?;
                hub.with_context(id, |ctx| {
                    let mut gradient = Gradient::linear(x0, y0, x1, y1);
                    for (offset, color) in stops {
                        gradient.add_color_stop(offset, color);
                    }
                    ctx.set_fill_gradient(gradient);
                })?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_fill_radial_gradient",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let x0 = number_arg(args.get(1), "canvas gradient x0")?;
                let y0 = number_arg(args.get(2), "canvas gradient y0")?;
                let r0 = number_arg(args.get(3), "canvas gradient r0")?;
                let x1 = number_arg(args.get(4), "canvas gradient x1")?;
                let y1 = number_arg(args.get(5), "canvas gradient y1")?;
                let r1 = number_arg(args.get(6), "canvas gradient r1")?;
                let stops_text = string_arg(args.get(7), "canvas gradient stops")?;
                let stops = parse_gradient_stops(&stops_text)?;
                hub.with_context(id, |ctx| {
                    let mut gradient = Gradient::radial(x0, y0, r0, x1, y1, r1);
                    for (offset, color) in stops {
                        gradient.add_color_stop(offset, color);
                    }
                    ctx.set_fill_gradient(gradient);
                })?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_clip",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let rule = args
                    .get(1)
                    .and_then(JsValue::as_str)
                    .map(FillRule::parse)
                    .unwrap_or(FillRule::Nonzero);
                hub.with_context(id, |ctx| ctx.clip_with_rule(rule))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_clip_bounds",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let bounds = hub.with_context(id, |ctx| ctx.clip_bounds())?;
                Ok(match bounds {
                    Some((x0, y0, x1, y1)) => {
                        JsValue::String(format!("[{x0},{y0},{x1},{y1}]"))
                    }
                    None => JsValue::Null,
                })
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_save",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.save())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_restore",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.restore())?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_pixel",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let x = i32_arg(args.get(1), "canvas pixel x")?;
                let y = i32_arg(args.get(2), "canvas pixel y")?;
                if x < 0 || y < 0 {
                    return Ok(JsValue::Null);
                }
                let pixel = hub.with_context(id, |ctx| {
                    ctx.canvas().pixel(x as u32, y as u32)
                })?;
                Ok(match pixel {
                    Some(color) => JsValue::String(format!(
                        "[{},{},{},{}]",
                        color.r, color.g, color.b, color.a
                    )),
                    None => JsValue::Null,
                })
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_size",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let size = hub.with_context(id, |ctx| {
                    (ctx.canvas().width(), ctx.canvas().height())
                })?;
                Ok(JsValue::String(format!("[{},{}]", size.0, size.1)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_resize",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let width = u32_arg(args.get(1), "canvas width")?;
                let height = u32_arg(args.get(2), "canvas height")?;
                Ok(JsValue::Bool(hub.resize(id, width, height)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_remove",
            jawn_web_core::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(hub.remove(id)))
            })),
        )?;
        runtime.eval(JAWNOS_CANVAS_SHIM_JS)?;
        Ok(())
    }
}

/// JavaScript that exposes the canvas host functions as a synchronous
/// `jawnosCanvas` helper. Scene presentation of a canvas follows.
pub const JAWNOS_CANVAS_SHIM_JS: &str = r##"
(function () {
  function makeGradient(kind, coords) {
    var stops = [];
    return {
      _jawnGradient: true,
      kind: kind,
      coords: coords,
      addColorStop: function (offset, color) {
        stops.push([Number(offset), String(color)]);
      },
      _stops: function () {
        var out = [];
        for (var i = 0; i < stops.length; i++) {
          out.push(stops[i][0] + "=" + stops[i][1]);
        }
        return out.join(";");
      }
    };
  }
  function replayPath(ctx, path) {
    ctx.beginPath();
    for (var i = 0; i < path._ops.length; i++) {
      var op = path._ops[i];
      if (typeof ctx[op[0]] === "function") {
        ctx[op[0]].apply(ctx, op.slice(1));
      }
    }
  }

  /* Path2D (A7): a retained path for ctx.fill(path)/stroke(path)/clip(path).
     The constructor takes an SVG path-data string or another Path2D, matching
     the DOM surface the Guide's persona_canvas.js builds its rig through. */
  function Path2D(source) {
    if (!(this instanceof Path2D)) { throw new TypeError("Path2D requires new"); }
    this._jawnPath2D = true;
    this._ops = [];
    if (typeof source === "string") {
      parsePathData(this, source);
    } else if (source && source._jawnPath2D) {
      for (var i = 0; i < source._ops.length; i++) {
        this._ops.push(source._ops[i].slice());
      }
    }
  }
  Path2D.prototype._add = function (name, args) {
    this._ops.push([name].concat(args));
  };
  Path2D.prototype.moveTo = function (x, y) { this._add("moveTo", [Number(x), Number(y)]); };
  Path2D.prototype.lineTo = function (x, y) { this._add("lineTo", [Number(x), Number(y)]); };
  Path2D.prototype.closePath = function () { this._add("closePath", []); };
  Path2D.prototype.rect = function (x, y, w, h) {
    this._add("rect", [Number(x), Number(y), Number(w), Number(h)]);
  };
  Path2D.prototype.roundRect = function (x, y, w, h, radii) {
    this._add("roundRect", [Number(x), Number(y), Number(w), Number(h), radii]);
  };
  Path2D.prototype.quadraticCurveTo = function (cx, cy, x, y) {
    this._add("quadraticCurveTo", [Number(cx), Number(cy), Number(x), Number(y)]);
  };
  Path2D.prototype.bezierCurveTo = function (cx1, cy1, cx2, cy2, x, y) {
    this._add("bezierCurveTo", [
      Number(cx1), Number(cy1), Number(cx2), Number(cy2), Number(x), Number(y)
    ]);
  };
  Path2D.prototype.arc = function (cx, cy, r, start, end, ccw) {
    this._add("arc", [Number(cx), Number(cy), Number(r), Number(start), Number(end), !!ccw]);
  };
  Path2D.prototype.arcTo = function (x1, y1, x2, y2, radius) {
    this._add("arcTo", [Number(x1), Number(y1), Number(x2), Number(y2), Number(radius)]);
  };
  Path2D.prototype.ellipse = function (cx, cy, rx, ry, rot, start, end, ccw) {
    this._add("ellipse", [Number(cx), Number(cy), Number(rx), Number(ry), Number(rot), Number(start), Number(end), !!ccw]);
  };
  Path2D.prototype.addPath = function (path, transform) {
    if (!path || !path._jawnPath2D) { return; }
    for (var i = 0; i < path._ops.length; i++) {
      var op = path._ops[i];
      var args = op.slice(1);
      if (transform) {
        if (op[0] === "rect") {
          var rx = transform.a * args[0] + transform.c * args[1] + transform.e;
          var ry = transform.b * args[0] + transform.d * args[1] + transform.f;
          args[0] = rx; args[1] = ry;
          args[2] = transform.a * args[2];
          args[3] = transform.d * args[3];
        } else if (op[0] === "moveTo" || op[0] === "lineTo" || op[0] === "quadraticCurveTo" || op[0] === "bezierCurveTo" || op[0] === "arcTo") {
          for (var j = 0; j + 1 < args.length; j += 2) {
            var px = args[j], py = args[j + 1];
            args[j] = transform.a * px + transform.c * py + transform.e;
            args[j + 1] = transform.b * px + transform.d * py + transform.f;
          }
        }
      }
      this._ops.push([op[0]].concat(args));
    }
  };
  function parsePathData(path, data) {
    var s = String(data || "");
    var i = 0, n = s.length, cmd = "", nums = [];
    function isSep(ch) { return ch === " " || ch === "\t" || ch === "\n" || ch === "\r" || ch === ","; }
    function skip() { while (i < n && isSep(s.charAt(i))) { i++; } }
    function number() {
      skip();
      var start = i;
      if (s.charAt(i) === "+" || s.charAt(i) === "-") { i++; }
      while (i < n && s.charAt(i) >= "0" && s.charAt(i) <= "9") { i++; }
      if (s.charAt(i) === ".") { i++; while (i < n && s.charAt(i) >= "0" && s.charAt(i) <= "9") { i++; } }
      if (s.charAt(i) === "e" || s.charAt(i) === "E") {
        var save = i; i++;
        if (s.charAt(i) === "+" || s.charAt(i) === "-") { i++; }
        var digits = i;
        while (i < n && s.charAt(i) >= "0" && s.charAt(i) <= "9") { i++; }
        if (i === digits) { i = save; }
      }
      if (i === start) { return null; }
      return parseFloat(s.slice(start, i));
    }
    function flag() { skip(); var ch = s.charAt(i); i++; return ch === "1"; }
    var cx = 0, cy = 0, sx = 0, sy = 0, lastCtrlX = 0, lastCtrlY = 0, lastCmd = "";
    while (i < n) {
      skip();
      if (i >= n) { break; }
      var ch = s.charAt(i);
      if ((ch >= "A" && ch <= "Z") || (ch >= "a" && ch <= "z")) { cmd = ch; i++; }
      if (!cmd) { i++; continue; }
      var rel = cmd === cmd.toLowerCase();
      var c = cmd.toUpperCase();
      if (c === "Z") { path.closePath(); cx = sx; cy = sy; lastCmd = c; continue; }
      if (c === "M" || c === "L") {
        var x = number(), y = number();
        if (x === null || y === null) { i++; continue; }
        if (rel) { x += cx; y += cy; }
        if (c === "M") {
          path.moveTo(x, y); sx = x; sy = y;
          cmd = rel ? "l" : "L";
        } else {
          path.lineTo(x, y);
        }
        cx = x; cy = y; lastCmd = c;
      } else if (c === "H" || c === "V") {
        var v = number();
        if (v === null) { i++; continue; }
        if (c === "H") { var hx = rel ? cx + v : v; path.lineTo(hx, cy); cx = hx; }
        else { var vy = rel ? cy + v : v; path.lineTo(cx, vy); cy = vy; }
        lastCmd = c;
      } else if (c === "C" || c === "S" || c === "Q" || c === "T") {
        var x1, y1, x2, y2, ex, ey;
        if (c === "C") {
          x1 = number(); y1 = number(); x2 = number(); y2 = number(); ex = number(); ey = number();
          if (ex === null) { i++; continue; }
          if (rel) { x1 += cx; y1 += cy; x2 += cx; y2 += cy; ex += cx; ey += cy; }
          path.bezierCurveTo(x1, y1, x2, y2, ex, ey);
          lastCtrlX = x2; lastCtrlY = y2;
        } else if (c === "S") {
          x2 = number(); y2 = number(); ex = number(); ey = number();
          if (ex === null) { i++; continue; }
          if (rel) { x2 += cx; y2 += cy; ex += cx; ey += cy; }
          x1 = cx; y1 = cy;
          if (lastCmd === "C" || lastCmd === "S") { x1 = 2 * cx - lastCtrlX; y1 = 2 * cy - lastCtrlY; }
          path.bezierCurveTo(x1, y1, x2, y2, ex, ey);
          lastCtrlX = x2; lastCtrlY = y2;
        } else if (c === "Q") {
          x1 = number(); y1 = number(); ex = number(); ey = number();
          if (ex === null) { i++; continue; }
          if (rel) { x1 += cx; y1 += cy; ex += cx; ey += cy; }
          path.quadraticCurveTo(x1, y1, ex, ey);
          lastCtrlX = x1; lastCtrlY = y1;
        } else {
          ex = number(); ey = number();
          if (ex === null) { i++; continue; }
          if (rel) { ex += cx; ey += cy; }
          x1 = cx; y1 = cy;
          if (lastCmd === "Q" || lastCmd === "T") { x1 = 2 * cx - lastCtrlX; y1 = 2 * cy - lastCtrlY; }
          path.quadraticCurveTo(x1, y1, ex, ey);
          lastCtrlX = x1; lastCtrlY = y1;
        }
        cx = ex; cy = ey; lastCmd = c;
      } else if (c === "A") {
        var rx = number(), ry = number(), rot = number(), large = flag(), sweep = flag();
        var ax = number(), ay = number();
        if (ay === null) { i++; continue; }
        if (rel) { ax += cx; ay += cy; }
        /* SVG elliptical arc: endpoint->centre conversion (spec F.6.5),
           honouring radii scaling, x-axis-rotation, large-arc and sweep. */
        var arx = Math.abs(rx), ary = Math.abs(ry);
        if (ax !== cx || ay !== cy) {
          if (!(arx > 0) || !(ary > 0)) {
            path.lineTo(ax, ay);
          } else {
            var phi = (Number(rot) || 0) * Math.PI / 180;
            var cosP = Math.cos(phi), sinP = Math.sin(phi);
            var dx = (cx - ax) / 2, dy = (cy - ay) / 2;
            var x1p = cosP * dx + sinP * dy;
            var y1p = -sinP * dx + cosP * dy;
            var lam = (x1p * x1p) / (arx * arx) + (y1p * y1p) / (ary * ary);
            if (lam > 1) { var sq = Math.sqrt(lam); arx *= sq; ary *= sq; }
            var num = arx * arx * ary * ary - arx * arx * y1p * y1p - ary * ary * x1p * x1p;
            var den = arx * arx * y1p * y1p + ary * ary * x1p * x1p;
            var co = (large !== sweep ? 1 : -1) * (den > 0 ? Math.sqrt(Math.max(0, num / den)) : 0);
            var cxp = co * arx * y1p / ary;
            var cyp = co * (-ary * x1p / arx);
            var ccx = cosP * cxp - sinP * cyp + (cx + ax) / 2;
            var ccy = sinP * cxp + cosP * cyp + (cy + ay) / 2;
            function angBetween(ux, uy, vx, vy) {
              var d = Math.sqrt((ux * ux + uy * uy) * (vx * vx + vy * vy));
              if (!d) { return 0; }
              var c = Math.max(-1, Math.min(1, (ux * vx + uy * vy) / d));
              var a = Math.acos(c);
              if (ux * vy - uy * vx < 0) { a = -a; }
              return a;
            }
            var th1 = angBetween(1, 0, (x1p - cxp) / arx, (y1p - cyp) / ary);
            var dth = angBetween((x1p - cxp) / arx, (y1p - cyp) / ary, (-x1p - cxp) / arx, (-y1p - cyp) / ary);
            if (!sweep && dth > 0) { dth -= 2 * Math.PI; }
            else if (sweep && dth < 0) { dth += 2 * Math.PI; }
            path.ellipse(ccx, ccy, arx, ary, phi, th1, th1 + dth, !sweep);
          }
        }
        cx = ax; cy = ay; lastCmd = c;
      } else {
        i++;
      }
    }
  }
  globalThis.Path2D = Path2D;

  function makeContext(id, width, height) {
    var ctx = {
      canvas: { width: width, height: height, _id: id },
      _id: id,
      _fillStyle: "#000000",
      _strokeStyle: "#000000",
      _lineWidth: 1,
      _lineCap: "butt",
      _lineJoin: "miter",
      _miterLimit: 10,
      _globalAlpha: 1,
      _shadowBlur: 0,
      _shadowColor: "rgba(0,0,0,0)",
      _shadowOffsetX: 0,
      _shadowOffsetY: 0,
      _globalCompositeOperation: "source-over",
      _font: "10px sans-serif",
      _textAlign: "start",
      _textBaseline: "alphabetic",
      _pathX: 0,
      _pathY: 0,
      _pathOpen: false,
      fillRect: function (x, y, w, h) {
        __jawn_canvas_fill_rect(this._id, Number(x), Number(y), Number(w), Number(h));
      },
      clearRect: function (x, y, w, h) {
        __jawn_canvas_clear_rect(this._id, Number(x), Number(y), Number(w), Number(h));
      },
      strokeRect: function (x, y, w, h) {
        __jawn_canvas_stroke_rect(this._id, Number(x), Number(y), Number(w), Number(h));
      },
      roundRect: function (x, y, w, h, radii) {
        var list = [];
        if (Array.isArray(radii)) { list = radii.slice(0, 4); }
        else if (radii !== undefined && radii !== null) { list = [radii]; }
        this._pathX = Number(x); this._pathY = Number(y); this._pathOpen = true;
        __jawn_canvas_round_rect(
          this._id, Number(x), Number(y), Number(w), Number(h),
          list.map(Number).join(",")
        );
      },
      createPattern: function (source, repetition) {
        if (!source) { return null; }
        var sourceId = source._canvasId !== undefined ? source._canvasId : source._id;
        if (sourceId === undefined) { return null; }
        var patternId = Number(__jawn_canvas_create_pattern(
          sourceId, String(repetition || "repeat")
        ));
        if (!patternId) { return null; }
        return {
          _jawnPattern: true,
          _patternId: patternId,
          repetition: String(repetition || "repeat")
        };
      },
      fillText: function (text, x, y) {
        __jawn_canvas_fill_text(this._id, String(text), Number(x), Number(y));
      },
      strokeText: function (text, x, y) {
        __jawn_canvas_stroke_text(this._id, String(text), Number(x), Number(y));
      },
      measureText: function (text) {
        return { width: Number(__jawn_canvas_measure_text(this._id, String(text))) };
      },
      getImageData: function (x, y, w, h) {
        var raw = String(__jawn_canvas_get_image_data(
          this._id, Number(x), Number(y), Number(w), Number(h)
        ));
        var parts = raw.split(",");
        var width = Number(parts[0]);
        var height = Number(parts[1]);
        var data = [];
        for (var i = 2; i < parts.length; i++) { data.push(Number(parts[i])); }
        return { width: width, height: height, data: data };
      },
      putImageData: function (imageData, x, y) {
        if (!imageData) { return; }
        var width = Number(imageData.width) || 0;
        var height = Number(imageData.height) || 0;
        var data = imageData.data || [];
        var parts = [];
        for (var i = 0; i < data.length; i++) { parts.push(Number(data[i])); }
        __jawn_canvas_put_image_data(
          this._id, Number(x), Number(y), width, height, parts.join(",")
        );
      },
      createImageData: function (width, height) {
        var w = Math.max(0, Math.floor(Number(width) || 0));
        var h = Math.max(0, Math.floor(Number(height) || 0));
        var data = [];
        for (var i = 0; i < w * h * 4; i++) { data.push(0); }
        return { width: w, height: h, data: data };
      },
      drawImage: function (source, a, b, c, d, e, f, g, h) {
        if (!source) { return; }
        var sw = Number(source.naturalWidth || source.width) || 0;
        var sh = Number(source.naturalHeight || source.height) || 0;
        var args;
        if (arguments.length === 3) {
          args = [0, 0, sw, sh, Number(a), Number(b), sw, sh];
        } else if (arguments.length === 5) {
          args = [0, 0, sw, sh, Number(a), Number(b), Number(c), Number(d)];
        } else {
          args = [Number(a), Number(b), Number(c), Number(d), Number(e), Number(f), Number(g), Number(h)];
        }
        if (source._jawnImageId !== undefined) {
          __jawn_canvas_draw_image(
            this._id, Number(source._jawnImageId),
            args[0], args[1], args[2], args[3],
            args[4], args[5], args[6], args[7]
          );
          return;
        }
        var sourceId = source._canvasId !== undefined ? source._canvasId : source._id;
        if (sourceId === undefined) { return; }
        __jawn_canvas_draw_canvas(
          this._id, sourceId,
          args[0], args[1], args[2], args[3],
          args[4], args[5], args[6], args[7]
        );
      },
      beginPath: function () {
        this._pathOpen = false;
        __jawn_canvas_begin_path(this._id);
      },
      moveTo: function (x, y) {
        this._pathX = Number(x); this._pathY = Number(y); this._pathOpen = true;
        __jawn_canvas_move_to(this._id, Number(x), Number(y));
      },
      lineTo: function (x, y) {
        this._pathX = Number(x); this._pathY = Number(y); this._pathOpen = true;
        __jawn_canvas_line_to(this._id, Number(x), Number(y));
      },
      closePath: function () { __jawn_canvas_close_path(this._id); },
      rect: function (x, y, w, h) {
        this._pathX = Number(x); this._pathY = Number(y); this._pathOpen = true;
        __jawn_canvas_rect(this._id, Number(x), Number(y), Number(w), Number(h));
      },
      quadraticCurveTo: function (cx, cy, x, y) {
        this._pathX = Number(x); this._pathY = Number(y); this._pathOpen = true;
        __jawn_canvas_quadratic_curve(
          this._id, Number(cx), Number(cy), Number(x), Number(y)
        );
      },
      bezierCurveTo: function (cx1, cy1, cx2, cy2, x, y) {
        this._pathX = Number(x); this._pathY = Number(y); this._pathOpen = true;
        __jawn_canvas_bezier_curve(
          this._id, Number(cx1), Number(cy1), Number(cx2), Number(cy2),
          Number(x), Number(y)
        );
      },
      arc: function (cx, cy, radius, start, end, anticlockwise) {
        __jawn_canvas_arc(
          this._id, Number(cx), Number(cy), Number(radius),
          Number(start), Number(end), !!anticlockwise
        );
        this._pathX = Number(cx) + Number(radius) * Math.cos(Number(start));
        this._pathY = Number(cy) + Number(radius) * Math.sin(Number(start));
        this._pathOpen = true;
      },
      ellipse: function (cx, cy, rx, ry, rotation, start, end, anticlockwise) {
        __jawn_canvas_ellipse(
          this._id, Number(cx), Number(cy), Number(rx), Number(ry),
          Number(rotation), Number(start), Number(end), !!anticlockwise
        );
        this._pathX = Number(cx) + Number(rx) * Math.cos(Number(start));
        this._pathY = Number(cy) + Number(ry) * Math.sin(Number(start));
        this._pathOpen = true;
      },
      // arcTo(x1, y1, x2, y2, r): the tangent arc between the two lines from
      // the current point. roundRectPath in clickfx.js / clothesline.js builds
      // every pill and rounded card with it (job 00000483); derived here from
      // the current point and drawn with lineTo + arc.
      arcTo: function (x1, y1, x2, y2, radius) {
        x1 = Number(x1); y1 = Number(y1); x2 = Number(x2); y2 = Number(y2);
        radius = Number(radius);
        if (!this._pathOpen) { this.moveTo(x1, y1); return; }
        var x0 = this._pathX, y0 = this._pathY;
        if (!(radius >= 0)) { this.lineTo(x1, y1); return; }
        var v1x = x0 - x1, v1y = y0 - y1, v2x = x2 - x1, v2y = y2 - y1;
        var len1 = Math.sqrt(v1x * v1x + v1y * v1y);
        var len2 = Math.sqrt(v2x * v2x + v2y * v2y);
        var cross = v1x * v2y - v1y * v2x;
        if (len1 === 0 || len2 === 0 || radius === 0 || Math.abs(cross) < 1e-9) {
          this.lineTo(x1, y1);
          return;
        }
        var dot = (v1x * v2x + v1y * v2y) / (len1 * len2);
        var theta = Math.acos(Math.max(-1, Math.min(1, dot)));
        var dist = Math.min(radius / Math.tan(theta / 2), len1, len2);
        var rr = dist * Math.tan(theta / 2);
        var t1x = x1 + v1x / len1 * dist, t1y = y1 + v1y / len1 * dist;
        var t2x = x1 + v2x / len2 * dist, t2y = y1 + v2y / len2 * dist;
        this.lineTo(t1x, t1y);
        var bx = v1x / len1 + v2x / len2, by = v1y / len1 + v2y / len2;
        var blen = Math.sqrt(bx * bx + by * by);
        var cdist = rr / Math.sin(theta / 2);
        var acx = x1 + bx / blen * cdist, acy = y1 + by / blen * cdist;
        var a1 = Math.atan2(t1y - acy, t1x - acx);
        var a2 = Math.atan2(t2y - acy, t2x - acx);
        this.arc(acx, acy, rr, a1, a2, cross > 0);
        this._pathX = t2x; this._pathY = t2y;
      },
      save: function () { __jawn_canvas_save(this._id); },
      restore: function () { return !!__jawn_canvas_restore(this._id); },
      translate: function (x, y) {
        __jawn_canvas_translate(this._id, Number(x), Number(y));
      },
      scale: function (x, y) {
        __jawn_canvas_scale(this._id, Number(x), Number(y));
      },
      rotate: function (radians) {
        __jawn_canvas_rotate(this._id, Number(radians));
      },
      transform: function (a, b, c, d, e, f) {
        __jawn_canvas_transform(
          this._id, Number(a), Number(b), Number(c), Number(d), Number(e), Number(f)
        );
      },
      setTransform: function (a, b, c, d, e, f) {
        __jawn_canvas_set_transform(
          this._id, Number(a), Number(b), Number(c), Number(d), Number(e), Number(f)
        );
      },
      resetTransform: function () { __jawn_canvas_reset_transform(this._id); },
      getTransform: function () {
        var m = JSON.parse(String(__jawn_canvas_current_transform(this._id)));
        return { a: m[0], b: m[1], c: m[2], d: m[3], e: m[4], f: m[5] };
      },
      createLinearGradient: function (x0, y0, x1, y1) {
        return makeGradient("linear", [
          Number(x0), Number(y0), Number(x1), Number(y1)
        ]);
      },
      createRadialGradient: function (x0, y0, r0, x1, y1, r1) {
        return makeGradient("radial", [
          Number(x0), Number(y0), Number(r0), Number(x1), Number(y1), Number(r1)
        ]);
      },
      clip: function (path, rule) {
        var r = "nonzero";
        if (path && path._jawnPath2D) { replayPath(this, path); }
        else if (typeof path === "string") { r = path; }
        if (typeof rule === "string") { r = rule; }
        __jawn_canvas_clip(this._id, String(r));
      },
      fill: function (path, rule) {
        var r = "nonzero";
        if (path && path._jawnPath2D) { replayPath(this, path); }
        else if (typeof path === "string") { r = path; }
        if (typeof rule === "string") { r = rule; }
        __jawn_canvas_fill(this._id, String(r));
      },
      stroke: function (path) {
        if (path && path._jawnPath2D) { replayPath(this, path); }
        __jawn_canvas_stroke(this._id);
      },
      getPixel: function (x, y) {
        var raw = __jawn_canvas_pixel(this._id, Number(x), Number(y));
        return raw === null ? null : JSON.parse(String(raw));
      }
    };
    Object.defineProperty(ctx, "fillStyle", {
      get: function () { return this._fillStyle; },
      set: function (value) {
        if (value && value._jawnGradient) {
          var stops = value._stops();
          var c = value.coords;
          if (value.kind === "linear") {
            __jawn_canvas_fill_linear_gradient(
              this._id, c[0], c[1], c[2], c[3], stops
            );
          } else {
            __jawn_canvas_fill_radial_gradient(
              this._id, c[0], c[1], c[2], c[3], c[4], c[5], stops
            );
          }
          this._fillStyle = "gradient";
          return;
        }
        if (value && value._jawnPattern) {
          if (__jawn_canvas_fill_pattern(this._id, value._patternId)) {
            this._fillStyle = "pattern";
          }
          return;
        }
        if (__jawn_canvas_fill_style(this._id, String(value))) {
          this._fillStyle = String(value);
        }
      }
    });
    Object.defineProperty(ctx, "strokeStyle", {
      get: function () { return this._strokeStyle; },
      set: function (value) {
        if (__jawn_canvas_stroke_style(this._id, String(value))) {
          this._strokeStyle = String(value);
        }
      }
    });
    Object.defineProperty(ctx, "lineWidth", {
      get: function () { return this._lineWidth; },
      set: function (value) {
        __jawn_canvas_line_width(this._id, Number(value));
        this._lineWidth = Number(value);
      }
    });
    Object.defineProperty(ctx, "globalAlpha", {
      get: function () { return this._globalAlpha; },
      set: function (value) {
        __jawn_canvas_global_alpha(this._id, Math.round(Number(value) * 255));
        this._globalAlpha = Number(value);
      }
    });
    Object.defineProperty(ctx, "lineCap", {
      get: function () { return this._lineCap; },
      set: function (value) {
        if (__jawn_canvas_line_cap(this._id, String(value))) {
          this._lineCap = String(value).toLowerCase();
        }
      }
    });
    Object.defineProperty(ctx, "lineJoin", {
      get: function () { return this._lineJoin; },
      set: function (value) {
        if (__jawn_canvas_line_join(this._id, String(value))) {
          this._lineJoin = String(value).toLowerCase();
        }
      }
    });
    Object.defineProperty(ctx, "miterLimit", {
      get: function () { return this._miterLimit; },
      set: function (value) {
        if (__jawn_canvas_miter_limit(this._id, Number(value))) {
          this._miterLimit = Number(value);
        }
      }
    });
    Object.defineProperty(ctx, "globalCompositeOperation", {
      get: function () { return this._globalCompositeOperation; },
      set: function (value) {
        if (__jawn_canvas_composite(this._id, String(value))) {
          this._globalCompositeOperation = String(value).toLowerCase();
        }
      }
    });
    Object.defineProperty(ctx, "shadowBlur", {
      get: function () { return this._shadowBlur; },
      set: function (value) {
        if (__jawn_canvas_shadow_blur(this._id, Number(value))) {
          this._shadowBlur = Number(value);
        }
      }
    });
    Object.defineProperty(ctx, "shadowColor", {
      get: function () { return this._shadowColor; },
      set: function (value) {
        if (__jawn_canvas_shadow_color(this._id, String(value))) {
          this._shadowColor = String(value);
        }
      }
    });
    Object.defineProperty(ctx, "shadowOffsetX", {
      get: function () { return this._shadowOffsetX; },
      set: function (value) {
        if (__jawn_canvas_shadow_offset_x(this._id, Number(value))) {
          this._shadowOffsetX = Number(value);
        }
      }
    });
    Object.defineProperty(ctx, "shadowOffsetY", {
      get: function () { return this._shadowOffsetY; },
      set: function (value) {
        if (__jawn_canvas_shadow_offset_y(this._id, Number(value))) {
          this._shadowOffsetY = Number(value);
        }
      }
    });
    ctx.setLineDash = function (segments) {
      var list = Array.isArray(segments) ? segments : [];
      if (__jawn_canvas_set_line_dash(this._id, list.join(","))) {
        this._lineDash = list.slice();
      }
    };
    ctx.getLineDash = function () {
      return this._lineDash ? this._lineDash.slice() : [];
    };
    Object.defineProperty(ctx, "lineDashOffset", {
      get: function () { return this._lineDashOffset || 0; },
      set: function (value) {
        var offset = Number(value);
        __jawn_canvas_set_line_dash_offset(this._id, offset);
        this._lineDashOffset = offset;
      }
    });
    Object.defineProperty(ctx, "font", {
      get: function () { return this._font; },
      set: function (value) {
        if (__jawn_canvas_font(this._id, String(value))) {
          this._font = String(value);
        }
      }
    });
    Object.defineProperty(ctx, "textAlign", {
      get: function () { return this._textAlign; },
      set: function (value) {
        if (__jawn_canvas_text_align(this._id, String(value))) {
          this._textAlign = String(value);
        }
      }
    });
    Object.defineProperty(ctx, "textBaseline", {
      get: function () { return this._textBaseline; },
      set: function (value) {
        if (__jawn_canvas_text_baseline(this._id, String(value))) {
          this._textBaseline = String(value);
        }
      }
    });
    return ctx;
  }
  globalThis.jawnosCanvas = {
    create: function (width, height) {
      var id = __jawn_canvas_create(Number(width) || 1, Number(height) || 1);
      var size = JSON.parse(String(__jawn_canvas_size(id)));
      var ctx = makeContext(id, size[0], size[1]);
      return {
        width: size[0],
        height: size[1],
        _id: id,
        getContext: function (type) {
          return String(type) === "2d" ? ctx : null;
        },
        remove: function () { return __jawn_canvas_remove(id); }
      };
    },
    resize: function (id, width, height) {
      return !!__jawn_canvas_resize(Number(id), Number(width) || 1, Number(height) || 1);
    }
  };
})();
"##;

fn id_arg(value: Option<&JsValue>) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .ok_or_else(|| JsError::new("canvas id must be a non-negative number"))?;
    Ok(number as u32)
}

fn u32_arg(value: Option<&JsValue>, what: &str) -> Result<u32, JsError> {
    let number = number_arg(value, what)?;
    Ok(number.max(0.0).min(u32::MAX as f64) as u32)
}

fn i32_arg(value: Option<&JsValue>, what: &str) -> Result<i32, JsError> {
    let number = number_arg(value, what)?;
    Ok(number.round().clamp(i32::MIN as f64, i32::MAX as f64) as i32)
}

fn number_arg(value: Option<&JsValue>, what: &str) -> Result<f64, JsError> {
    value
        .and_then(JsValue::as_f64)
        .filter(|number| number.is_finite())
        .ok_or_else(|| JsError::new(format!("{what} must be a number")))
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

fn parse_gradient_stops(text: &str) -> Result<Vec<(f64, Color)>, JsError> {
    let mut stops = Vec::new();
    for part in text.split(';') {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        let Some((offset, color)) = part.split_once('=') else {
            return Err(JsError::new(format!("malformed gradient stop {part:?}")));
        };
        let offset: f64 = offset
            .trim()
            .parse()
            .map_err(|_| JsError::new(format!("bad gradient stop offset {offset:?}")))?;
        if !offset.is_finite() || !(0.0..=1.0).contains(&offset) {
            return Err(JsError::new("gradient stop offset must be in 0..1"));
        }
        let parsed = parse_color(color.trim())
            .ok_or_else(|| JsError::new(format!("bad gradient stop colour {color:?}")))?;
        stops.push((offset, parsed));
    }
    if stops.is_empty() {
        return Err(JsError::new("gradient needs at least one colour stop"));
    }
    Ok(stops)
}

fn rect_args(args: &[JsValue]) -> Result<(i32, i32, i32, i32), JsError> {
    let x = i32_arg(args.get(1), "canvas x")?;
    let y = i32_arg(args.get(2), "canvas y")?;
    let w = i32_arg(args.get(3), "canvas width")?;
    let h = i32_arg(args.get(4), "canvas height")?;
    Ok((x, y, w, h))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn canvas2d_curves_arc_rect_and_save_restore() {
        let mut context = Canvas2D::new(32, 32);
        assert!(context.set_fill_style("#ff0000"));
        context.save();
        assert_eq!(context.saved_states(), 1);
        assert!(context.set_fill_style("#0000ff"));
        assert!(context.restore());
        assert!(!context.restore());
        assert_eq!(context.fill_style(), Color::rgba(255, 0, 0, 255));
        context.fill_rect(0, 0, 2, 2);
        assert_eq!(context.canvas().pixel(1, 1), Some(Color::rgba(255, 0, 0, 255)));

        context.begin_path();
        context.rect(4, 4, 4, 4);
        context.set_fill_style("#00ff00");
        context.fill();
        assert_eq!(context.canvas().pixel(5, 5), Some(Color::rgba(0, 255, 0, 255)));
        assert_eq!(context.canvas().pixel(9, 9), Some(Color::TRANSPARENT));

        let mut curved = Canvas2D::new(24, 24);
        curved.set_fill_style("#0000ff");
        curved.begin_path();
        curved.move_to(1, 1);
        curved.quadratic_curve_to(20, 1, 20, 20);
        curved.close_path();
        curved.fill();
        let opaque = curved
            .canvas()
            .pixels()
            .chunks_exact(4)
            .filter(|chunk| chunk[3] > 0)
            .count();
        assert!(opaque > 10, "quadratic curve fills pixels");

        let mut cubic = Canvas2D::new(24, 24);
        cubic.set_stroke_style("black");
        cubic.begin_path();
        cubic.move_to(1, 12);
        cubic.bezier_curve_to(8, 0, 16, 24, 23, 12);
        cubic.stroke();
        let opaque = cubic
            .canvas()
            .pixels()
            .chunks_exact(4)
            .filter(|chunk| chunk[3] > 0)
            .count();
        assert!(opaque > 10, "cubic curve strokes pixels");

        let mut circle = Canvas2D::new(24, 24);
        circle.set_fill_style("lime");
        circle.begin_path();
        circle.arc(12.0, 12.0, 6.0, 0.0, std::f64::consts::TAU, false);
        circle.close_path();
        circle.fill();
        assert_eq!(circle.canvas().pixel(12, 12), Some(Color::rgba(0, 255, 0, 255)));
        assert_eq!(circle.canvas().pixel(1, 1), Some(Color::TRANSPARENT));
        circle.begin_path();
        circle.arc(4.0, 4.0, 2.0, 0.0, std::f64::consts::PI, false);
        circle.close_path();
        circle.set_fill_style("#ff0000");
        circle.fill();
        assert_eq!(circle.canvas().pixel(4, 5), Some(Color::rgba(255, 0, 0, 255)));
        circle.begin_path();
        circle.arc(1.0, 1.0, 0.0, 0.0, 1.0, false);
        circle.arc(1.0, 1.0, -1.0, 0.0, 1.0, false);
    }

    #[test]
    fn canvas2d_affine_transforms_move_rects_paths_and_restore() {
        let mut shifted = Canvas2D::new(24, 24);
        shifted.set_fill_style("red");
        shifted.translate(8.0, 4.0);
        shifted.fill_rect(0, 0, 4, 4);
        assert_eq!(shifted.canvas().pixel(10, 6), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(shifted.canvas().pixel(1, 1), Some(Color::TRANSPARENT));

        let mut scaled = Canvas2D::new(24, 24);
        scaled.set_fill_style("lime");
        scaled.scale(2.0, 2.0);
        scaled.fill_rect(1, 1, 2, 2);
        assert_eq!(scaled.canvas().pixel(3, 3), Some(Color::rgba(0, 255, 0, 255)));
        assert_eq!(scaled.canvas().pixel(1, 1), Some(Color::TRANSPARENT));

        let mut turned = Canvas2D::new(32, 32);
        turned.set_fill_style("blue");
        turned.translate(16.0, 16.0);
        turned.rotate(std::f64::consts::FRAC_PI_2);
        turned.fill_rect(0, -4, 8, 4);
        // The quarter turn maps the rect to x 16..20, y 16..24.
        assert_eq!(turned.canvas().pixel(18, 20), Some(Color::rgba(0, 0, 255, 255)));
        assert_eq!(turned.canvas().pixel(14, 20), Some(Color::TRANSPARENT));

        let mut saved = Canvas2D::new(16, 16);
        saved.translate(4.0, 4.0);
        saved.save();
        saved.translate(4.0, 4.0);
        assert_eq!(saved.current_transform()[4], 8.0);
        assert!(saved.restore());
        assert_eq!(saved.current_transform()[4], 4.0);
        saved.set_transform(2.0, 0.0, 0.0, 3.0, 1.0, 1.0);
        assert_eq!(saved.current_transform(), [2.0, 0.0, 0.0, 3.0, 1.0, 1.0]);
        saved.reset_transform();
        assert_eq!(saved.current_transform(), [1.0, 0.0, 0.0, 1.0, 0.0, 0.0]);

        // A transformed path point is device-space by the time it is filled.
        let mut path = Canvas2D::new(16, 16);
        path.set_fill_style("red");
        path.translate(6.0, 6.0);
        path.begin_path();
        path.rect(0, 0, 4, 4);
        path.fill();
        assert_eq!(path.canvas().pixel(7, 7), Some(Color::rgba(255, 0, 0, 255)));
    }

    #[test]
    fn canvas_transform_host_functions_cross_the_seam() {
        use jawn_web_core::runtime::test_support::RecordingRuntime;
        let hub = CanvasHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("jawnosCanvas"))
            .unwrap();
        for needle in [
            "translate: function",
            "scale: function",
            "rotate: function",
            "setTransform: function",
            "resetTransform: function",
            "getTransform: function",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the canvas shim");
        }
        let id = runtime
            .call_global("__jawn_canvas_create", &[16.0.into(), 16.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_translate",
                &[id.into(), 5.0.into(), 6.0.into()],
            )
            .unwrap();
        let matrix = runtime
            .call_global("__jawn_canvas_current_transform", &[id.into()])
            .unwrap();
        assert_eq!(matrix, JsValue::String("[1,0,0,1,5,6]".into()));
        runtime
            .call_global(
                "__jawn_canvas_set_transform",
                &[
                    id.into(),
                    2.0.into(),
                    0.0.into(),
                    0.0.into(),
                    3.0.into(),
                    1.0.into(),
                    1.0.into(),
                ],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_current_transform", &[id.into()])
                .unwrap(),
            JsValue::String("[2,0,0,3,1,1]".into())
        );
        runtime
            .call_global("__jawn_canvas_reset_transform", &[id.into()])
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_current_transform", &[id.into()])
                .unwrap(),
            JsValue::String("[1,0,0,1,0,0]".into())
        );
    }

    #[test]
    fn canvas_curves_arc_and_state_host_functions_cross_the_seam() {
        use jawn_web_core::runtime::test_support::RecordingRuntime;
        let hub = CanvasHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("jawnosCanvas"))
            .unwrap();
        for needle in [
            "quadraticCurveTo",
            "bezierCurveTo",
            "arc: function",
            "rect: function",
            "save: function",
            "restore: function",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the canvas shim");
        }
        let id = runtime
            .call_global("__jawn_canvas_create", &[16.0.into(), 16.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global("__jawn_canvas_arc", &[id.into(), 8.0.into(), 8.0.into(), 4.0.into(), 0.0.into(), std::f64::consts::TAU.into(), false.into()])
            .unwrap();
        runtime
            .call_global("__jawn_canvas_fill", &[id.into()])
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_pixel", &[id.into(), 8.0.into(), 8.0.into()])
                .unwrap(),
            JsValue::String("[0,0,0,255]".into())
        );
        runtime
            .call_global("__jawn_canvas_save", &[id.into()])
            .unwrap();
        runtime
            .call_global("__jawn_canvas_fill_style", &[id.into(), "#ff0000".into()])
            .unwrap();
        runtime
            .call_global("__jawn_canvas_rect", &[id.into(), 0.0.into(), 0.0.into(), 2.0.into(), 2.0.into()])
            .unwrap();
        runtime
            .call_global("__jawn_canvas_fill", &[id.into()])
            .unwrap();
        assert_eq!(
            runtime.call_global("__jawn_canvas_restore", &[id.into()]).unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime.call_global("__jawn_canvas_restore", &[id.into()]).unwrap(),
            JsValue::Bool(false)
        );
        runtime
            .call_global("__jawn_canvas_quadratic_curve", &[id.into(), 4.0.into(), 0.0.into(), 8.0.into(), 4.0.into()])
            .unwrap();
        runtime
            .call_global("__jawn_canvas_bezier_curve", &[id.into(), 1.0.into(), 1.0.into(), 2.0.into(), 2.0.into(), 3.0.into(), 3.0.into()])
            .unwrap();
        assert!(runtime
            .call_global("__jawn_canvas_arc", &[id.into(), "bad".into(), 0.0.into()])
            .is_err());
    }

    #[test]
    fn canvas_scene_node_presents_rgba_pixels_into_the_scene() {
        let mut context = Canvas2D::new(2, 1);
        context.set_fill_style("#ff0000");
        context.fill_rect(0, 0, 1, 1);
        context.set_fill_style("#0000ff");
        context.fill_rect(1, 0, 1, 1);
        let canvas = context.into_canvas();
        let image = canvas.image_data();
        assert_eq!((image.width, image.height), (2, 1));
        assert_eq!(image.pixels[0], Color::rgba(255, 0, 0, 255));
        assert_eq!(image.pixels[1], Color::rgba(0, 0, 255, 255));

        let mut scene = Scene::new();
        let node = canvas.scene_node(Rect::new(0, 0, 4, 2));
        scene.insert(node);
        let mut target = jawn_ui::FrameBuffer::new(4, 2);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(target.pixel(1, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(target.pixel(2, 0), Color::rgba(0, 0, 255, 255));
        assert_eq!(target.pixel(3, 1), Color::rgba(0, 0, 255, 255));
    }

    #[test]
    fn canvas_hub_presents_a_canvas_into_a_scene() {
        let hub = CanvasHub::new();
        let id = hub.create(2, 1);
        hub.with_context(id, |context| {
            context.set_fill_style("#00ff00");
            context.fill_rect(0, 0, 2, 1);
        })
        .unwrap();
        let bounds = Rect::new(1, 1, 4, 2);
        let node = hub.scene_node(id, bounds).expect("live canvas");
        assert!(matches!(node.paint, jawn_ui::Paint::Image { .. }));
        let mut scene = Scene::new();
        let node_id = hub.present(id, bounds, &mut scene).unwrap();
        assert!(scene.node(node_id).is_some());
        let mut target = jawn_ui::FrameBuffer::new(6, 4);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(2, 2), Color::rgba(0, 255, 0, 255));
        assert_eq!(
            hub.present(id + 100, bounds, &mut scene).unwrap_err().message,
            format!("unknown canvas id {}", id + 100)
        );
    }

    #[test]
    fn fill_rect_blends_clips_and_clears() {
        let mut canvas = Canvas::new(8, 8);
        assert_eq!(canvas.pixels().len(), 8 * 8 * 4);
        let red = Color::rgba(255, 0, 0, 255);
        canvas.fill_rect(-2, -2, 4, 4, red);
        assert_eq!(canvas.pixel(0, 0), Some(red));
        assert_eq!(canvas.pixel(1, 1), Some(red));
        assert_eq!(canvas.pixel(2, 2), Some(Color::TRANSPARENT));
        assert_eq!(canvas.pixel(10, 10), None);

        let blue = Color::rgba(0, 0, 255, 128);
        canvas.fill_rect(0, 0, 2, 2, blue);
        let blended = canvas.pixel(0, 0).unwrap();
        assert_eq!(blended.a, 255);
        assert_eq!(blended.r, 127);
        assert_eq!(blended.b, 128);

        canvas.clear_rect(0, 0, 2, 2);
        assert_eq!(canvas.pixel(0, 0), Some(Color::TRANSPARENT));
        assert_eq!(canvas.pixel(3, 3), Some(Color::TRANSPARENT));
        assert_eq!(canvas.pixel(1, 1), Some(Color::TRANSPARENT));
        assert_eq!(canvas.pixel(0, 0).unwrap().r, 0);
    }

    #[test]
    fn clear_rect_whole_canvas_zeroes_pixels_and_clipped_clears_stay_scoped() {
        let mut canvas = Canvas::new(4, 3);
        let paint = Color::rgba(10, 20, 30, 255);
        canvas.fill_rect(0, 0, 4, 3, paint);
        // The whole-canvas clear takes the fast fill path.
        canvas.clear_rect(0, 0, 4, 3);
        for y in 0..3 {
            for x in 0..4 {
                assert_eq!(
                    canvas.pixel(x, y),
                    Some(Color::TRANSPARENT),
                    "pixel {x},{y} cleared"
                );
            }
        }
        // A clipped whole-canvas clear still clears only the clip.
        canvas.fill_rect(0, 0, 4, 3, paint);
        canvas.set_clip_bounds(Some((1, 1, 3, 2)));
        canvas.clear_rect(0, 0, 4, 3);
        assert_eq!(canvas.pixel(0, 0), Some(paint), "outside the clip stays");
        assert_eq!(canvas.pixel(1, 1), Some(Color::TRANSPARENT), "inside the clip cleared");
        assert_eq!(canvas.pixel(3, 2), Some(paint), "outside the clip stays");
    }

    #[test]
    fn stroke_rect_and_line_paint_once() {
        let mut canvas = Canvas::new(8, 8);
        let black = Color::BLACK;
        canvas.stroke_rect(0, 0, 8, 8, black, 1);
        assert_eq!(canvas.pixel(0, 0), Some(black));
        assert_eq!(canvas.pixel(4, 0), Some(black));
        assert_eq!(canvas.pixel(0, 4), Some(black));
        assert_eq!(canvas.pixel(7, 7), Some(black));
        assert_eq!(canvas.pixel(4, 4), Some(Color::TRANSPARENT));

        let mut line_canvas = Canvas::new(8, 8);
        line_canvas.stroke_line(0, 0, 0, 7, black, 1);
        for y in 0..8 {
            assert_eq!(line_canvas.pixel(0, y), Some(black), "y={y}");
        }
        assert_eq!(line_canvas.pixel(1, 0), Some(Color::TRANSPARENT));

        let mut wide = Canvas::new(8, 8);
        let half = Color::rgba(255, 0, 0, 128);
        wide.stroke_line(0, 0, 0, 7, half, 2);
        let first = wide.pixel(0, 0).unwrap();
        let second = wide.pixel(1, 0).unwrap();
        assert_eq!(first, second, "each pixel is painted once");

        let mut diagonal = Canvas::new(8, 8);
        diagonal.stroke_line(0, 0, 7, 7, black, 1);
        assert_eq!(diagonal.pixel(0, 0), Some(black));
        assert_eq!(diagonal.pixel(7, 7), Some(black));
        assert_eq!(diagonal.pixel(3, 4), Some(Color::TRANSPARENT));
    }

    #[test]
    fn fill_polygon_scanline_fills_interior() {
        let mut canvas = Canvas::new(12, 12);
        let green = Color::rgba(0, 200, 0, 255);
        canvas.fill_polygon(&[(0, 0), (10, 0), (0, 10)], green);
        assert_eq!(canvas.pixel(0, 0), Some(green));
        assert_eq!(canvas.pixel(2, 2), Some(green));
        assert_eq!(canvas.pixel(8, 8), Some(Color::TRANSPARENT));
        assert_eq!(canvas.pixel(9, 9), Some(Color::TRANSPARENT));
        canvas.fill_polygon(&[(0, 0), (2, 0)], green);
        assert_eq!(canvas.pixel(10, 10), Some(Color::TRANSPARENT));
    }

    #[test]
    fn canvas2d_state_styles_paths_and_global_alpha() {
        let mut context = Canvas2D::new(10, 10);
        assert!(context.set_fill_style("#ff0000"));
        assert!(!context.set_fill_style("not-a-colour"));
        assert!(context.set_stroke_style("black"));
        context.set_line_width(1.0);
        assert_eq!(context.line_width(), 1.0);

        context.fill_rect(1, 1, 3, 3);
        let red = Color::rgba(255, 0, 0, 255);
        assert_eq!(context.canvas().pixel(1, 1), Some(red));
        assert_eq!(context.canvas().pixel(4, 4), Some(Color::TRANSPARENT));

        context.begin_path();
        context.move_to(0, 0);
        context.line_to(8, 0);
        context.line_to(0, 8);
        context.close_path();
        context.set_fill_style("lime");
        context.set_global_alpha(128);
        context.set_line_width(2.0);
        context.fill();
        let filled = context.canvas().pixel(1, 1).unwrap();
        assert_eq!(filled.a, 255);
        assert!(filled.g > 120, "{filled:?}");

        context.begin_path();
        context.move_to(0, 9);
        context.line_to(9, 9);
        context.stroke();
        let stroked = context.canvas().pixel(4, 9).unwrap();
        assert_eq!(stroked.r, 0);
        assert_eq!(stroked.g, 0);

        let mut outline = Canvas2D::new(6, 6);
        outline.set_stroke_style("blue");
        outline.stroke_rect(0, 0, 6, 6);
        assert_eq!(outline.canvas().pixel(0, 0), Some(Color::rgba(0, 0, 255, 255)));
        assert_eq!(outline.canvas().pixel(3, 3), Some(Color::TRANSPARENT));
        let canvas = outline.into_canvas();
        assert_eq!(canvas.width(), 6);
        assert_eq!(canvas.height(), 6);
    }

    #[test]
    fn canvas_line_dash_validates_odd_repeats_clears_and_offset() {
        let mut context = Canvas2D::new(10, 10);

        // A valid even-length list round-trips unchanged.
        assert!(context.set_line_dash(&[4.0, 2.0, 1.0, 3.0]));
        assert_eq!(context.line_dash(), vec![4.0, 2.0, 1.0, 3.0]);

        // An odd-length valid list is repeated once to make it even.
        assert!(context.set_line_dash(&[5.0, 3.0, 2.0]));
        assert_eq!(
            context.line_dash(),
            vec![5.0, 3.0, 2.0, 5.0, 3.0, 2.0]
        );

        // A negative segment is rejected and the prior dash is unchanged.
        assert!(!context.set_line_dash(&[1.0, -2.0]));
        assert_eq!(
            context.line_dash(),
            vec![5.0, 3.0, 2.0, 5.0, 3.0, 2.0]
        );

        // A non-finite segment is likewise rejected and leaves state unchanged.
        assert!(!context.set_line_dash(&[1.0, f64::NAN]));
        assert_eq!(
            context.line_dash(),
            vec![5.0, 3.0, 2.0, 5.0, 3.0, 2.0]
        );

        // An empty slice clears the dash pattern.
        assert!(context.set_line_dash(&[]));
        assert!(context.line_dash().is_empty());

        // Offset set/get; non-finite values are ignored.
        context.set_line_dash_offset(2.5);
        assert_eq!(context.line_dash_offset(), 2.5);
        context.set_line_dash_offset(f64::INFINITY);
        assert_eq!(context.line_dash_offset(), 2.5);
        context.set_line_dash_offset(f64::NAN);
        assert_eq!(context.line_dash_offset(), 2.5);

        // save()/restore() preserve the dash pattern and offset.
        assert!(context.set_line_dash(&[7.0, 4.0]));
        context.set_line_dash_offset(1.0);
        context.save();
        assert!(context.set_line_dash(&[2.0]));
        context.set_line_dash_offset(9.0);
        assert_eq!(context.line_dash(), vec![2.0, 2.0]);
        assert_eq!(context.line_dash_offset(), 9.0);
        assert!(context.restore());
        assert_eq!(context.line_dash(), vec![7.0, 4.0]);
        assert_eq!(context.line_dash_offset(), 1.0);
    }

    #[test]
    fn canvas_hub_host_functions_cross_the_runtime_seam() {
        use jawn_web_core::runtime::test_support::RecordingRuntime;
        let hub = CanvasHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("jawnosCanvas")));
        let id = runtime
            .call_global("__jawn_canvas_create", &[8.0.into(), 8.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_canvas_fill_style",
                    &[id.into(), "#ff0000".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        runtime
            .call_global(
                "__jawn_canvas_fill_rect",
                &[id.into(), 0.0.into(), 0.0.into(), 4.0.into(), 4.0.into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_canvas_pixel",
                    &[id.into(), 1.0.into(), 1.0.into()]
                )
                .unwrap(),
            JsValue::String("[255,0,0,255]".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_canvas_pixel",
                    &[id.into(), 9.0.into(), 9.0.into()]
                )
                .unwrap(),
            JsValue::Null
        );
        runtime
            .call_global(
                "__jawn_canvas_stroke_style",
                &[id.into(), "black".into()],
            )
            .unwrap();
        runtime
            .call_global("__jawn_canvas_begin_path", &[id.into()])
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_move_to",
                &[id.into(), 0.0.into(), 0.0.into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_line_to",
                &[id.into(), 7.0.into(), 0.0.into()],
            )
            .unwrap();
        runtime
            .call_global("__jawn_canvas_stroke", &[id.into()])
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_canvas_pixel",
                    &[id.into(), 3.0.into(), 0.0.into()]
                )
                .unwrap(),
            JsValue::String("[0,0,0,255]".into())
        );
        runtime
            .call_global(
                "__jawn_canvas_clear_rect",
                &[id.into(), 0.0.into(), 0.0.into(), 4.0.into(), 4.0.into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_canvas_pixel",
                    &[id.into(), 1.0.into(), 1.0.into()]
                )
                .unwrap(),
            JsValue::String("[0,0,0,0]".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_size", &[id.into()])
                .unwrap(),
            JsValue::String("[8,8]".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_remove", &[id.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(runtime
            .call_global("__jawn_canvas_size", &[id.into()])
            .is_err());
    }

    #[test]
    fn canvas_gradients_paint_stops_and_radial_rings() {
        let mut linear = Canvas2D::new(16, 16);
        let mut gradient = Gradient::linear(0.0, 0.0, 16.0, 0.0);
        assert!(gradient.add_color_stop(1.0, Color::rgba(0, 0, 255, 255)));
        assert!(gradient.add_color_stop(0.0, Color::rgba(255, 0, 0, 255)));
        assert!(!gradient.add_color_stop(1.5, Color::rgba(0, 0, 0, 255)));
        assert_eq!(gradient.stops().len(), 2);
        linear.set_fill_gradient(gradient);
        linear.fill_rect(0, 0, 16, 16);
        let left = linear.canvas().pixel(0, 0).unwrap();
        assert!(left.r > 240 && left.b < 20, "left {left:?}");
        let right = linear.canvas().pixel(15, 0).unwrap();
        assert!(right.b > 240 && right.r < 20, "right {right:?}");
        let middle = linear.canvas().pixel(7, 0).unwrap();
        assert!(middle.r > 100 && middle.b > 100, "middle {middle:?}");
        assert!(linear.set_fill_style("#00ff00"));
        assert!(linear.fill_gradient().is_none(), "a colour replaces the gradient");

        let mut radial = Canvas2D::new(16, 16);
        let mut ring = Gradient::radial(8.0, 8.0, 0.0, 8.0, 8.0, 8.0);
        ring.add_color_stop(0.0, Color::rgba(255, 255, 255, 255));
        ring.add_color_stop(1.0, Color::rgba(0, 0, 0, 255));
        radial.set_fill_gradient(ring);
        radial.fill_rect(0, 0, 16, 16);
        assert!(radial.canvas().pixel(8, 8).unwrap().r > 200);
        assert!(radial.canvas().pixel(0, 0).unwrap().r < 60);
    }

    #[test]
    fn canvas_clip_bounds_paths_and_restores() {
        let mut context = Canvas2D::new(16, 16);
        assert!(context.set_fill_style("#ff0000"));
        context.begin_path();
        context.rect(4, 4, 4, 4);
        context.clip();
        assert_eq!(context.clip_bounds(), Some((4, 4, 8, 8)));
        context.fill_rect(0, 0, 16, 16);
        let red = Color::rgba(255, 0, 0, 255);
        assert_eq!(context.canvas().pixel(5, 5), Some(red));
        assert_eq!(context.canvas().pixel(1, 1), Some(Color::TRANSPARENT));
        assert_eq!(context.canvas().pixel(9, 9), Some(Color::TRANSPARENT));

        context.save();
        context.clip_rect(5, 5, 2, 2);
        assert_eq!(context.clip_bounds(), Some((5, 5, 7, 7)));
        context.clear_rect(0, 0, 16, 16);
        assert_eq!(context.canvas().pixel(5, 5), Some(Color::TRANSPARENT));
        assert_eq!(context.canvas().pixel(4, 4), Some(red), "outside the clip stays");
        assert!(context.restore());
        assert_eq!(context.clip_bounds(), Some((4, 4, 8, 8)));
        assert!(context.set_fill_style("#00ff00"));
        context.fill_rect(0, 0, 16, 16);
        assert_eq!(context.canvas().pixel(4, 4), Some(Color::rgba(0, 255, 0, 255)));
        assert_eq!(context.canvas().pixel(8, 8), Some(Color::TRANSPARENT));
    }

    #[test]
    fn canvas_gradient_and_clip_host_functions_cross_the_seam() {
        use jawn_web_core::runtime::test_support::RecordingRuntime;
        let hub = CanvasHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("jawnosCanvas"))
            .unwrap();
        for needle in [
            "createLinearGradient: function",
            "createRadialGradient: function",
            "addColorStop: function",
            "clip: function",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the canvas shim");
        }
        let id = runtime
            .call_global("__jawn_canvas_create", &[16.0.into(), 16.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_canvas_fill_linear_gradient",
                    &[
                        id.into(),
                        0.0.into(),
                        0.0.into(),
                        16.0.into(),
                        0.0.into(),
                        "0=#ff0000;1=#0000ff".into()
                    ]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        runtime
            .call_global(
                "__jawn_canvas_fill_rect",
                &[id.into(), 0.0.into(), 0.0.into(), 16.0.into(), 16.0.into()],
            )
            .unwrap();
        let left = runtime
            .call_global("__jawn_canvas_pixel", &[id.into(), 0.0.into(), 0.0.into()])
            .unwrap();
        match left {
            JsValue::String(text) => assert!(text.starts_with("[2"), "{text}"),
            other => panic!("unexpected pixel {other:?}"),
        }
        runtime
            .call_global("__jawn_canvas_begin_path", &[id.into()])
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_rect",
                &[id.into(), 4.0.into(), 4.0.into(), 4.0.into(), 4.0.into()],
            )
            .unwrap();
        runtime
            .call_global("__jawn_canvas_clip", &[id.into()])
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_clip_bounds", &[id.into()])
                .unwrap(),
            JsValue::String("[4,4,8,8]".into())
        );
        runtime
            .call_global("__jawn_canvas_fill_style", &[id.into(), "#00ff00".into()])
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_fill_rect",
                &[id.into(), 0.0.into(), 0.0.into(), 16.0.into(), 16.0.into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_pixel", &[id.into(), 5.0.into(), 5.0.into()])
                .unwrap(),
            JsValue::String("[0,255,0,255]".into())
        );
        let outer = runtime
            .call_global("__jawn_canvas_pixel", &[id.into(), 1.0.into(), 1.0.into()])
            .unwrap();
        match outer {
            JsValue::String(text) => assert!(!text.starts_with("[0,"), "{text}"),
            other => panic!("unexpected pixel {other:?}"),
        }
        assert!(runtime
            .call_global(
                "__jawn_canvas_fill_linear_gradient",
                &[
                    id.into(),
                    0.0.into(),
                    0.0.into(),
                    16.0.into(),
                    0.0.into(),
                    "bad".into()
                ]
            )
            .is_err());
    }

    #[test]
    fn canvas_text_draws_glyphs_measures_and_aligns() {
        // An unresolvable family keeps the bitmap font, so these metrics
        // stay exact; the resolved-face path has its own test below.
        let mut context = Canvas2D::new(40, 20);
        assert!(context.set_fill_style("#ffffff"));
        assert!(context.set_font("7px jawn-no-such-mono"));
        assert_eq!(context.font(), "7px jawn-no-such-mono");
        assert_eq!(context.measure_text("A"), 5);
        assert!(context.set_text_baseline("top"));
        context.fill_text("A", 0, 0);
        assert_eq!(
            context.canvas().pixel(2, 0),
            Some(Color::rgba(255, 255, 255, 255))
        );
        assert_eq!(context.canvas().pixel(0, 0), Some(Color::TRANSPARENT));

        let mut right = Canvas2D::new(40, 20);
        right.set_fill_style("#ffffff");
        right.set_font("7px jawn-no-such-mono");
        right.set_text_baseline("top");
        assert!(right.set_text_align("right"));
        right.fill_text("A", 10, 0);
        assert_eq!(
            right.canvas().pixel(7, 0),
            Some(Color::rgba(255, 255, 255, 255))
        );
        assert_eq!(right.canvas().pixel(2, 0), Some(Color::TRANSPARENT));

        let mut big = Canvas2D::new(40, 40);
        assert!(big.set_font("14px jawn-no-such-mono"));
        assert_eq!(big.measure_text("A"), 10);
        assert!(!big.set_font("no size here"));

        context.save();
        assert!(context.set_font("14px jawn-no-such-mono"));
        assert!(context.set_text_align("center"));
        assert!(context.restore());
        assert_eq!(context.font(), "7px jawn-no-such-mono");
        assert_eq!(context.text_align(), "start");
        assert_eq!(context.text_baseline(), "top");
    }

    #[test]
    fn canvas_text_uses_resolved_family_face_when_available() {
        // Job 00000605: ctx.font families resolve through the same catalog
        // DOM text uses; measuring and painting follow the real face when
        // one loads, and the bitmap font otherwise.
        let Some(stack) = jawn_web_text::text::stack_for_family("monospace") else {
            return;
        };
        let mut context = Canvas2D::new(40, 20);
        assert!(context.set_fill_style("#ffffff"));
        assert!(context.set_font("7px monospace"));
        assert_eq!(
            context.measure_text("A"),
            jawn_web_text::text::stack_text_width(&stack, "A", 1)
        );
        assert!(context.set_text_baseline("top"));
        context.fill_text("A", 0, 0);
        let mut bitmap = Canvas2D::new(40, 20);
        bitmap.set_fill_style("#ffffff");
        bitmap.set_font("7px jawn-no-such-mono");
        bitmap.set_text_baseline("top");
        bitmap.fill_text("A", 0, 0);
        let differs = (0..20).any(|y| {
            (0..40).any(|x| {
                context.canvas().pixel(x, y) != bitmap.canvas().pixel(x, y)
            })
        });
        assert!(differs, "resolved face paints differently from the bitmap font");
        // save/restore carries the family (and its resolution) with it.
        context.save();
        assert!(context.set_font("14px jawn-no-such-mono"));
        assert_eq!(context.measure_text("A"), 10);
        assert!(context.restore());
        assert_eq!(
            context.measure_text("A"),
            jawn_web_text::text::stack_text_width(&stack, "A", 1)
        );
    }

    #[test]
    fn canvas_text_host_functions_cross_the_seam() {
        use jawn_web_core::runtime::test_support::RecordingRuntime;
        let hub = CanvasHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("jawnosCanvas"))
            .unwrap();
        for needle in ["fillText: function", "measureText: function", "__jawn_canvas_fill_text"] {
            assert!(shim.contains(needle), "{needle} missing from the canvas shim");
        }
        let id = runtime
            .call_global("__jawn_canvas_create", &[24.0.into(), 16.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_font", &[id.into(), "7px jawn-no-such-mono".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_measure_text", &[id.into(), "A".into()])
                .unwrap(),
            JsValue::Number(5.0)
        );
        runtime
            .call_global(
                "__jawn_canvas_fill_style",
                &[id.into(), "#ffffff".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_text_baseline",
                &[id.into(), "top".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_fill_text",
                &[id.into(), "A".into(), 0.0.into(), 0.0.into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_pixel", &[id.into(), 2.0.into(), 0.0.into()])
                .unwrap(),
            JsValue::String("[255,255,255,255]".into())
        );
    }

    #[test]
    fn canvas_image_data_reads_and_replaces_regions() {
        let mut context = Canvas2D::new(8, 8);
        context.set_fill_style("#ff0000");
        context.fill_rect(2, 2, 2, 2);
        let data = context.get_image_data(2, 2, 2, 2);
        assert_eq!((data.width, data.height), (2, 2));
        assert_eq!(data.pixels[0], Color::rgba(255, 0, 0, 255));
        assert_eq!(data.pixels[3], Color::rgba(255, 0, 0, 255));
        let outside = context.get_image_data(-1, -1, 1, 1);
        assert_eq!(outside.pixels[0], Color::TRANSPARENT);
        let patch = ImageData {
            width: 1,
            height: 1,
            pixels: vec![Color::rgba(0, 0, 255, 255)],
        };
        context.put_image_data(3, 3, &patch);
        assert_eq!(
            context.canvas().pixel(3, 3),
            Some(Color::rgba(0, 0, 255, 255))
        );
        context.clip_rect(0, 0, 2, 2);
        context.put_image_data(5, 5, &patch);
        assert_eq!(
            context.canvas().pixel(5, 5),
            Some(Color::rgba(0, 0, 255, 255))
        );
    }

    #[test]
    fn canvas_image_data_host_functions_cross_the_seam() {
        use jawn_web_core::runtime::test_support::RecordingRuntime;
        let hub = CanvasHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("jawnosCanvas"))
            .unwrap();
        for needle in [
            "getImageData: function",
            "putImageData: function",
            "__jawn_canvas_get_image_data",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the canvas shim");
        }
        let id = runtime
            .call_global("__jawn_canvas_create", &[4.0.into(), 4.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_fill_style",
                &[id.into(), "#ff0000".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_fill_rect",
                &[id.into(), 1.0.into(), 1.0.into(), 1.0.into(), 1.0.into()],
            )
            .unwrap();
        let raw = runtime
            .call_global(
                "__jawn_canvas_get_image_data",
                &[id.into(), 1.0.into(), 1.0.into(), 1.0.into(), 1.0.into()],
            )
            .unwrap();
        match raw {
            JsValue::String(text) => assert_eq!(text, "1,1,255,0,0,255"),
            other => panic!("unexpected image data {other:?}"),
        }
        runtime
            .call_global(
                "__jawn_canvas_put_image_data",
                &[
                    id.into(),
                    2.0.into(),
                    2.0.into(),
                    1.0.into(),
                    1.0.into(),
                    "0,0,255,255".into(),
                ],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_pixel", &[id.into(), 2.0.into(), 2.0.into()])
                .unwrap(),
            JsValue::String("[0,0,255,255]".into())
        );
        assert!(runtime
            .call_global(
                "__jawn_canvas_put_image_data",
                &[
                    id.into(),
                    0.0.into(),
                    0.0.into(),
                    1.0.into(),
                    1.0.into(),
                    "0,0,255".into(),
                ],
            )
            .is_err());
    }

    #[test]
    fn canvas_stroke_text_and_ellipse_draw_outlines_and_ovals() {
        let mut context = Canvas2D::new(40, 20);
        assert!(context.set_fill_style("#0000ff"));
        assert!(context.set_stroke_style("#ff0000"));
        assert!(context.set_font("7px monospace"));
        assert!(context.set_text_baseline("top"));
        context.stroke_text("A", 0, 0);
        let mut red = 0;
        let mut blue = 0;
        for y in 0..7 {
            for x in 0..5 {
                match context.canvas().pixel(x, y) {
                    Some(color) if color == Color::rgba(255, 0, 0, 255) => red += 1,
                    Some(color) if color == Color::rgba(0, 0, 255, 255) => blue += 1,
                    _ => {}
                }
            }
        }
        assert!(red > 0, "stroke text paints the glyph outline");
        assert_eq!(blue, 0, "stroke text does not paint the fill colour");

        let mut oval = Canvas2D::new(32, 32);
        oval.set_fill_style("#00ff00");
        oval.begin_path();
        oval.ellipse(16.0, 16.0, 10.0, 5.0, 0.0, 0.0, std::f64::consts::TAU, false);
        oval.fill();
        assert_eq!(
            oval.canvas().pixel(16, 16),
            Some(Color::rgba(0, 255, 0, 255))
        );
        assert_eq!(oval.canvas().pixel(2, 2), Some(Color::TRANSPARENT));
        assert_eq!(
            oval.canvas().pixel(24, 16),
            Some(Color::rgba(0, 255, 0, 255))
        );
    }

    #[test]
    fn canvas_stroke_text_and_ellipse_host_functions_cross_the_seam() {
        use jawn_web_core::runtime::test_support::RecordingRuntime;
        let hub = CanvasHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("jawnosCanvas"))
            .unwrap();
        for needle in [
            "strokeText: function",
            "ellipse: function",
            "__jawn_canvas_stroke_text",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the canvas shim");
        }
        let id = runtime
            .call_global("__jawn_canvas_create", &[32.0.into(), 32.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_fill_style",
                &[id.into(), "#00ff00".into()],
            )
            .unwrap();
        runtime
            .call_global("__jawn_canvas_begin_path", &[id.into()])
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_ellipse",
                &[
                    id.into(),
                    16.0.into(),
                    16.0.into(),
                    10.0.into(),
                    5.0.into(),
                    0.0.into(),
                    0.0.into(),
                    std::f64::consts::TAU.into(),
                    false.into(),
                ],
            )
            .unwrap();
        runtime
            .call_global("__jawn_canvas_fill", &[id.into()])
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_pixel", &[id.into(), 16.0.into(), 16.0.into()])
                .unwrap(),
            JsValue::String("[0,255,0,255]".into())
        );
        runtime
            .call_global(
                "__jawn_canvas_stroke_style",
                &[id.into(), "#ff0000".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_font",
                &[id.into(), "7px jawn-no-such-mono".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_text_baseline",
                &[id.into(), "top".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_stroke_text",
                &[id.into(), "A".into(), 0.0.into(), 0.0.into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_pixel", &[id.into(), 1.0.into(), 0.0.into()])
                .unwrap(),
            JsValue::String("[255,0,0,255]".into())
        );
    }

    #[test]
    fn canvas_draw_canvas_scales_and_applies_global_alpha() {
        let mut source = Canvas2D::new(4, 4);
        source.set_fill_style("#ff0000");
        source.fill_rect(1, 1, 1, 1);
        let mut dest = Canvas2D::new(8, 8);
        dest.draw_canvas(source.canvas(), 1, 1, 1, 1, 2, 2, 2, 2);
        assert_eq!(
            dest.canvas().pixel(2, 2),
            Some(Color::rgba(255, 0, 0, 255))
        );
        assert_eq!(
            dest.canvas().pixel(3, 3),
            Some(Color::rgba(255, 0, 0, 255))
        );
        assert_eq!(dest.canvas().pixel(4, 4), Some(Color::TRANSPARENT));
        assert_eq!(dest.canvas().pixel(1, 1), Some(Color::TRANSPARENT));
        let mut faded = Canvas2D::new(4, 4);
        faded.set_global_alpha(128);
        faded.draw_canvas(source.canvas(), 0, 0, 4, 4, 0, 0, 4, 4);
        let pixel = faded.canvas().pixel(1, 1).unwrap();
        assert!(pixel.a > 0 && pixel.a < 255, "global alpha fades drawImage");
    }

    #[test]
    fn composite_pixel_opaque_source_over_copies_without_blending() {
        let dst = Color::rgba(10, 20, 30, 128);
        let opaque = Color::rgba(200, 100, 50, 255);
        assert_eq!(composite_pixel(CompositeOp::SourceOver, dst, opaque), opaque);
        let faded = composite_pixel(CompositeOp::SourceOver, dst, Color::rgba(200, 100, 50, 128));
        assert!(
            faded.a > 128 && faded.a < 255,
            "a translucent source still blends"
        );
    }

    #[test]
    fn draw_canvas_respects_the_clip_and_leaves_outside_pixels_untouched() {
        let mut source = Canvas2D::new(4, 4);
        source.set_fill_style("#ff0000");
        source.fill_rect(0, 0, 4, 4);
        let mut dest = Canvas2D::new(8, 8);
        dest.set_fill_style("#0000ff");
        dest.fill_rect(0, 0, 8, 8);
        dest.clip_rect(0, 0, 4, 4);
        dest.draw_canvas(source.canvas(), 0, 0, 4, 4, 0, 0, 8, 8);
        assert_eq!(dest.canvas().pixel(0, 0), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(dest.canvas().pixel(3, 3), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(dest.canvas().pixel(4, 4), Some(Color::rgba(0, 0, 255, 255)));
        assert_eq!(dest.canvas().pixel(7, 7), Some(Color::rgba(0, 0, 255, 255)));
    }

    #[test]
    fn canvas_draw_image_and_create_image_data_cross_the_seam() {
        use jawn_web_core::runtime::test_support::RecordingRuntime;
        let hub = CanvasHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("jawnosCanvas"))
            .unwrap();
        for needle in [
            "drawImage: function",
            "createImageData: function",
            "__jawn_canvas_draw_canvas",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the canvas shim");
        }
        let source = runtime
            .call_global("__jawn_canvas_create", &[2.0.into(), 2.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_fill_style",
                &[source.into(), "#ff0000".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_fill_rect",
                &[source.into(), 1.0.into(), 1.0.into(), 1.0.into(), 1.0.into()],
            )
            .unwrap();
        let dest = runtime
            .call_global("__jawn_canvas_create", &[4.0.into(), 4.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_canvas_draw_canvas",
                &[
                    dest.into(),
                    source.into(),
                    0.0.into(),
                    0.0.into(),
                    2.0.into(),
                    2.0.into(),
                    1.0.into(),
                    1.0.into(),
                    2.0.into(),
                    2.0.into(),
                ],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_pixel", &[dest.into(), 2.0.into(), 2.0.into()])
                .unwrap(),
            JsValue::String("[255,0,0,255]".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_pixel", &[dest.into(), 3.0.into(), 3.0.into()])
                .unwrap(),
            JsValue::String("[0,0,0,0]".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_pixel", &[dest.into(), 1.0.into(), 1.0.into()])
                .unwrap(),
            JsValue::String("[0,0,0,0]".into())
        );
        assert!(runtime
            .call_global(
                "__jawn_canvas_draw_canvas",
                &[
                    dest.into(),
                    999.0.into(),
                    0.0.into(),
                    0.0.into(),
                    1.0.into(),
                    1.0.into(),
                    0.0.into(),
                    0.0.into(),
                    1.0.into(),
                    1.0.into(),
                ],
            )
            .is_err());
    }

    #[test]
    fn canvas_line_cap_join_miter_and_shadow_state() {
        let mut ctx = Canvas2D::new(16, 12);
        assert_eq!(ctx.line_cap(), "butt");
        assert_eq!(ctx.line_join(), "miter");
        assert_eq!(ctx.miter_limit(), 10.0);
        assert!(ctx.set_line_cap("round"));
        assert!(!ctx.set_line_cap("bogus"));
        assert!(ctx.set_line_join("bevel"));
        assert!(!ctx.set_line_join("bogus"));
        assert!(ctx.set_miter_limit(4.0));
        assert!(!ctx.set_miter_limit(0.0));
        assert!(ctx.set_shadow_blur(2.0));
        assert!(!ctx.set_shadow_blur(-1.0));
        assert!(ctx.set_shadow_color("#ff0000"));
        assert!(ctx.set_shadow_offset_x(1.0));
        assert!(ctx.set_shadow_offset_y(2.0));
        ctx.save();
        assert!(ctx.set_line_cap("square"));
        assert!(ctx.set_shadow_blur(0.0));
        assert!(ctx.restore());
        assert_eq!(ctx.line_cap(), "round");
        assert_eq!(ctx.line_join(), "bevel");
        assert_eq!(ctx.miter_limit(), 4.0);
        assert_eq!(ctx.shadow_blur(), 2.0);

        let mut butt = Canvas2D::new(16, 12);
        butt.set_stroke_style("black");
        butt.set_line_width(4.0);
        butt.begin_path();
        butt.move_to(4, 6);
        butt.line_to(12, 6);
        butt.stroke();
        assert_eq!(butt.canvas().pixel(2, 6), Some(Color::TRANSPARENT));
        let mut round = Canvas2D::new(16, 12);
        round.set_stroke_style("black");
        round.set_line_width(4.0);
        assert!(round.set_line_cap("round"));
        round.begin_path();
        round.move_to(4, 6);
        round.line_to(12, 6);
        round.stroke();
        assert!(round.canvas().pixel(2, 6).unwrap().a > 0);
    }

    #[test]
    fn canvas_shadow_paints_offset_and_blurred_shadows() {
        let mut ctx = Canvas2D::new(12, 12);
        ctx.set_fill_style("#00ff00");
        assert!(ctx.set_shadow_color("#ff0000"));
        assert!(ctx.set_shadow_offset_x(2.0));
        assert!(ctx.set_shadow_offset_y(2.0));
        ctx.fill_rect(1, 1, 4, 4);
        assert_eq!(ctx.canvas().pixel(5, 5), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(ctx.canvas().pixel(2, 2), Some(Color::rgba(0, 255, 0, 255)));
        assert_eq!(ctx.canvas().pixel(0, 0), Some(Color::TRANSPARENT));

        let mut blurred = Canvas2D::new(12, 12);
        blurred.set_fill_style("#00ff00");
        assert!(blurred.set_shadow_color("rgba(255,0,0,255)"));
        assert!(blurred.set_shadow_blur(2.0));
        blurred.fill_rect(4, 4, 2, 2);
        let edge = blurred.canvas().pixel(3, 4).unwrap();
        assert!(edge.a > 0 && edge.r == 255 && edge.g == 0);
    }

    #[test]
    fn canvas_composite_modes_change_the_blended_pixel() {
        let mut copy = Canvas2D::new(2, 2);
        copy.set_fill_style("#ff0000");
        copy.fill_rect(0, 0, 2, 2);
        assert!(copy.set_composite_op("copy"));
        copy.set_fill_style("#0000ff");
        copy.fill_rect(0, 0, 2, 2);
        assert_eq!(copy.canvas().pixel(0, 0), Some(Color::rgba(0, 0, 255, 255)));

        let mut multiply = Canvas2D::new(1, 1);
        multiply.set_fill_style("#ff8000");
        multiply.fill_rect(0, 0, 1, 1);
        assert!(multiply.set_composite_op("multiply"));
        multiply.set_fill_style("#0080ff");
        multiply.fill_rect(0, 0, 1, 1);
        assert_eq!(multiply.canvas().pixel(0, 0), Some(Color::rgba(0, 64, 0, 255)));
        assert!(!multiply.set_composite_op("bogus"));
        assert_eq!(multiply.composite(), CompositeOp::Multiply);

        let mut under = Canvas2D::new(1, 1);
        under.set_fill_style("#ff0000");
        under.fill_rect(0, 0, 1, 1);
        assert!(under.set_composite_op("destination-over"));
        under.set_fill_style("#0000ff");
        under.fill_rect(0, 0, 1, 1);
        assert_eq!(under.canvas().pixel(0, 0), Some(Color::rgba(255, 0, 0, 255)));
    }

    #[test]
    fn canvas_round_rect_clips_the_corners() {
        let mut ctx = Canvas2D::new(12, 12);
        ctx.set_fill_style("#00ff00");
        ctx.begin_path();
        ctx.round_rect(2, 2, 8, 8, &[3.0]);
        ctx.fill();
        assert_eq!(ctx.canvas().pixel(6, 6), Some(Color::rgba(0, 255, 0, 255)));
        assert_eq!(ctx.canvas().pixel(2, 2), Some(Color::TRANSPARENT));
        assert_ne!(ctx.canvas().pixel(4, 2), Some(Color::TRANSPARENT));
    }

    #[test]
    fn canvas_create_pattern_tiles_from_a_canvas() {
        let hub = CanvasHub::new();
        let source = hub.create(2, 2);
        hub.with_context(source, |ctx| {
            ctx.set_fill_style("#ff0000");
            ctx.fill_rect(0, 0, 1, 1);
            ctx.set_fill_style("#0000ff");
            ctx.fill_rect(1, 1, 1, 1);
        })
        .unwrap();
        let pattern = hub.create_pattern(source, "repeat").unwrap();
        let dest = hub.create(4, 4);
        assert!(hub.set_fill_pattern(dest, pattern).unwrap());
        hub.with_context(dest, |ctx| ctx.fill_rect(0, 0, 4, 4))
            .unwrap();
        let canvas = hub.context(dest).unwrap().canvas().clone();
        assert_eq!(canvas.pixel(0, 0), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(canvas.pixel(1, 1), Some(Color::rgba(0, 0, 255, 255)));
        assert_eq!(canvas.pixel(2, 2), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(canvas.pixel(3, 3), Some(Color::rgba(0, 0, 255, 255)));

        let once = hub.create_pattern(source, "no-repeat").unwrap();
        let dest2 = hub.create(4, 4);
        assert!(hub.set_fill_pattern(dest2, once).unwrap());
        hub.with_context(dest2, |ctx| ctx.fill_rect(0, 0, 4, 4))
            .unwrap();
        assert_eq!(
            hub.context(dest2).unwrap().canvas().pixel(2, 2),
            Some(Color::TRANSPARENT)
        );
        assert!(!hub.set_fill_pattern(dest2, 9999).unwrap());
    }

    #[test]
    fn canvas_breadth_host_functions_cross_the_runtime_seam() {
        use jawn_web_core::runtime::test_support::RecordingRuntime;
        let hub = CanvasHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        for needle in [
            "createPattern",
            "roundRect",
            "arcTo",
            "globalCompositeOperation",
            "shadowBlur",
            "lineCap",
            "lineJoin",
            "miterLimit",
        ] {
            assert!(
                runtime.evals.iter().any(|script| script.contains(needle)),
                "{needle} missing from the canvas shim"
            );
        }
        let id = runtime
            .call_global("__jawn_canvas_create", &[8.0.into(), 8.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_line_cap", &[id.into(), "round".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_line_cap", &[id.into(), "bogus".into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_canvas_composite",
                    &[id.into(), "multiply".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_canvas_shadow_color",
                    &[id.into(), "#ff0000".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        runtime
            .call_global(
                "__jawn_canvas_round_rect",
                &[
                    id.into(),
                    2.0.into(),
                    2.0.into(),
                    4.0.into(),
                    4.0.into(),
                    "2".into(),
                ],
            )
            .unwrap();
        let pattern = runtime
            .call_global(
                "__jawn_canvas_create_pattern",
                &[id.into(), "repeat".into()],
            )
            .unwrap()
            .as_f64()
            .unwrap();
        assert!(pattern > 0.0);
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_canvas_fill_pattern",
                    &[id.into(), pattern.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
    }

    #[test]
    fn canvas_gradient_under_transform_and_radial_focal() {
        // Gradient defined 0..1 horizontally, painted scaled 60x10 into 0..60.
        let mut ctx = Canvas2D::new(64, 16);
        let mut g = Gradient::linear(0.0, 0.0, 1.0, 0.0);
        g.add_color_stop(0.0, Color::rgba(255, 0, 0, 255));
        g.add_color_stop(1.0, Color::rgba(0, 0, 255, 255));
        ctx.set_fill_gradient(g);
        ctx.scale(60.0, 10.0);
        ctx.fill_rect(0, 0, 1, 1);
        let left = ctx.canvas().pixel(1, 5).unwrap();
        let right = ctx.canvas().pixel(58, 5).unwrap();
        assert!(left.r > 200 && left.b < 60, "left {left:?} should be red-ish");
        assert!(right.b > 200 && right.r < 60, "right {right:?} should be blue-ish");
        // Radial with offset focal centre: focal at (2,8) r0=0, outer (8,8) r1=8.
        // Pixel near focal must be start colour even though far from outer centre.
        let mut ctx2 = Canvas2D::new(16, 16);
        let mut rg = Gradient::radial(2.0, 8.0, 0.0, 8.0, 8.0, 8.0);
        rg.add_color_stop(0.0, Color::rgba(255, 255, 255, 255));
        rg.add_color_stop(1.0, Color::rgba(0, 0, 0, 255));
        ctx2.set_fill_gradient(rg);
        ctx2.fill_rect(0, 0, 16, 16);
        let near_focal = ctx2.canvas().pixel(2, 8).unwrap();
        assert!(near_focal.r > 180, "near focal {near_focal:?} should be light");
        let far = ctx2.canvas().pixel(15, 8).unwrap();
        assert!(far.r < near_focal.r, "far {far:?} darker than focal {near_focal:?}");
    }

    #[test]
    fn canvas_fill_rules_evenodd_and_nonzero_holes() {
        // Outer rect CW, inner rect same winding: evenodd hole transparent;
        // nonzero fills it. Inner opposite winding: nonzero hole.
        fn hole_ctx(inner_rev: bool, rule: FillRule) -> Canvas2D {
            let mut ctx = Canvas2D::new(20, 20);
            ctx.set_fill_style("#ff0000");
            ctx.begin_path();
            ctx.rect(2, 2, 16, 16);
            if inner_rev {
                ctx.move_to(6, 6);
                ctx.line_to(6, 14);
                ctx.line_to(14, 14);
                ctx.line_to(14, 6);
                ctx.close_path();
            } else {
                ctx.rect(6, 6, 8, 8);
            }
            ctx.fill_with_rule(rule);
            ctx
        }
        let eo = hole_ctx(false, FillRule::EvenOdd);
        assert_eq!(eo.canvas().pixel(10, 10), Some(Color::TRANSPARENT), "evenodd hole");
        assert_eq!(eo.canvas().pixel(3, 3), Some(Color::rgba(255, 0, 0, 255)));
        let nz_same = hole_ctx(false, FillRule::Nonzero);
        assert_eq!(nz_same.canvas().pixel(10, 10), Some(Color::rgba(255, 0, 0, 255)), "nonzero same winding fills");
        let nz_opp = hole_ctx(true, FillRule::Nonzero);
        assert_eq!(nz_opp.canvas().pixel(10, 10), Some(Color::TRANSPARENT), "nonzero opposite winding hole");
    }

    #[test]
    fn canvas_circular_clip_corners_transparent() {
        let mut ctx = Canvas2D::new(20, 20);
        ctx.set_fill_style("#ff0000");
        ctx.begin_path();
        ctx.arc(10.0, 10.0, 8.0, 0.0, std::f64::consts::TAU, false);
        ctx.close_path();
        ctx.clip();
        ctx.fill_rect(0, 0, 20, 20);
        assert_eq!(ctx.canvas().pixel(10, 10), Some(Color::rgba(255, 0, 0, 255)), "centre painted");
        assert_eq!(ctx.canvas().pixel(1, 1), Some(Color::TRANSPARENT), "bbox corner not painted");
        assert_eq!(ctx.canvas().pixel(18, 18), Some(Color::TRANSPARENT), "bbox corner not painted");
    }

    #[test]
    fn canvas_dash_gap_and_scaled_and_fractional_line_width() {
        // Dash: [4,4] on a 20px horizontal line -> gap pixel transparent.
        let mut ctx = Canvas2D::new(24, 8);
        ctx.set_stroke_style("#ff0000");
        ctx.set_line_width(1.0);
        assert!(ctx.set_line_dash(&[4.0, 4.0]));
        ctx.begin_path();
        ctx.move_to(0, 4);
        ctx.line_to(20, 4);
        ctx.stroke();
        assert_eq!(ctx.canvas().pixel(1, 4), Some(Color::rgba(255, 0, 0, 255)), "dash on");
        assert_eq!(ctx.canvas().pixel(6, 4), Some(Color::TRANSPARENT), "dash gap");
        // scale(3) + lineWidth 2 -> ~6px wide stroke covers centre +/-2.
        let mut ctx2 = Canvas2D::new(32, 32);
        ctx2.set_stroke_style("#ff0000");
        ctx2.scale(3.0, 3.0);
        ctx2.set_line_width(2.0);
        ctx2.begin_path();
        ctx2.move_to(0, 5);
        ctx2.line_to(10, 5);
        ctx2.stroke();
        // device centre y=15
        assert_eq!(ctx2.canvas().pixel(15, 15), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(ctx2.canvas().pixel(15, 13), Some(Color::rgba(255, 0, 0, 255)), "2px above centre covered at scale 3");
        assert_eq!(ctx2.canvas().pixel(15, 17), Some(Color::rgba(255, 0, 0, 255)), "2px below centre covered");
        // Fractional width 0.5 stays visible (at least 1 device px).
        let mut ctx3 = Canvas2D::new(16, 8);
        ctx3.set_stroke_style("#00ff00");
        ctx3.set_line_width(0.5);
        ctx3.begin_path();
        ctx3.move_to(0, 4);
        ctx3.line_to(15, 4);
        ctx3.stroke();
        assert_eq!(ctx3.canvas().pixel(7, 4), Some(Color::rgba(0, 255, 0, 255)), "fractional width visible");
    }
}
