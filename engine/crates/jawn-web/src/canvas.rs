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
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};

use jawn_ui::{
    draw_text_styled, text_size_styled, Color, FontFamily, ImageData, Node, NodeId, Rect, Scene,
    TextAlign, TextStyle, GLYPH_HEIGHT,
};

use crate::runtime::{JsError, JsRuntime, JsValue};
use crate::style::parse_color;

/// An RGBA pixel buffer (`width * height * 4` bytes, transparent by default).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Canvas {
    width: u32,
    height: u32,
    pixels: Vec<u8>,
    clip: Option<(i32, i32, i32, i32)>,
}

impl Canvas {
    pub fn new(width: u32, height: u32) -> Canvas {
        Canvas {
            width,
            height,
            pixels: vec![0; width as usize * height as usize * 4],
            clip: None,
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
        for row in y0..y1 {
            for column in x0..x1 {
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
        self.fill_rect_paint(x, y, width, height, |_, _| color);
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
        let mut min_y = i32::MAX;
        let mut max_y = i32::MIN;
        for &(_, y) in points {
            min_y = min_y.min(y);
            max_y = max_y.max(y);
        }
        let y_start = min_y.max(0);
        let y_end = max_y.min(self.height as i32);
        for y in y_start..y_end {
            let sample = y as f64 + 0.5;
            let mut crossings = Vec::new();
            for index in 0..points.len() {
                let (x0, y0) = points[index];
                let (x1, y1) = points[(index + 1) % points.len()];
                let y0 = y0 as f64;
                let y1 = y1 as f64;
                let inside = (y0 <= sample && y1 > sample) || (y1 <= sample && y0 > sample);
                if inside {
                    let x = x0 as f64 + (sample - y0) * (x1 as f64 - x0 as f64) / (y1 - y0);
                    crossings.push(x);
                }
            }
            crossings.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
            let mut pair = 0usize;
            while pair + 1 < crossings.len() {
                let left = crossings[pair];
                let right = crossings[pair + 1];
                let start = ((left - 0.5).ceil() as i32).max(0);
                let end = ((right - 0.5).ceil() as i32).min(self.width as i32);
                for x in start..end {
                    let color = paint(x, y);
                    self.blend_pixel(x, y, color);
                }
                pair += 2;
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
        let index = ((y as u32 * self.width + x as u32) * 4) as usize;
        if src.a == 255 {
            self.pixels[index] = src.r;
            self.pixels[index + 1] = src.g;
            self.pixels[index + 2] = src.b;
            self.pixels[index + 3] = 255;
            return;
        }
        let sa = src.a as u32;
        let da = self.pixels[index + 3] as u32;
        let out_a = sa + da * (255 - sa) / 255;
        if out_a == 0 {
            return;
        }
        let blend = |source: u8, dest: u32| -> u8 {
            let value = (source as u32 * sa + dest * da * (255 - sa) / 255) / out_a;
            value.min(255) as u8
        };
        let dr = self.pixels[index] as u32;
        let dg = self.pixels[index + 1] as u32;
        let db = self.pixels[index + 2] as u32;
        self.pixels[index] = blend(src.r, dr);
        self.pixels[index + 1] = blend(src.g, dg);
        self.pixels[index + 2] = blend(src.b, db);
        self.pixels[index + 3] = out_a as u8;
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
        self.color_at_offset(self.parameter_at(x as f64 + 0.5, y as f64 + 0.5))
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
            GradientKind::Radial { r0, x1, y1, r1, .. } => {
                let span = r1 - r0;
                if span <= 0.0 {
                    0.0
                } else {
                    let dx = x - x1;
                    let dy = y - y1;
                    ((dx * dx + dy * dy).sqrt() - r0) / span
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

/// Saved drawing state for `Canvas2D::save`/`restore`.
#[derive(Clone, Debug, PartialEq)]
struct Canvas2DState {
    fill_style: Color,
    fill_gradient: Option<Gradient>,
    stroke_style: Color,
    line_width: i32,
    global_alpha: u8,
    dash: Vec<f64>,
    dash_offset: f64,
    transform: Affine,
    clip_bounds: Option<(i32, i32, i32, i32)>,
    font: String,
    font_scale: i32,
    font_family: FontFamily,
    text_align: String,
    text_baseline: String,
}

/// A Canvas 2D drawing state over one [`Canvas`].
#[derive(Clone, Debug)]
pub struct Canvas2D {
    canvas: Canvas,
    fill_style: Color,
    fill_gradient: Option<Gradient>,
    stroke_style: Color,
    line_width: i32,
    global_alpha: u8,
    dash: Vec<f64>,
    dash_offset: f64,
    transform: Affine,
    clip_bounds: Option<(i32, i32, i32, i32)>,
    path: Vec<PathCommand>,
    saved: Vec<Canvas2DState>,
    font: String,
    font_scale: i32,
    font_family: FontFamily,
    text_align: String,
    text_baseline: String,
}

impl Canvas2D {
    pub fn new(width: u32, height: u32) -> Canvas2D {
        Canvas2D {
            canvas: Canvas::new(width, height),
            fill_style: Color::BLACK,
            fill_gradient: None,
            stroke_style: Color::BLACK,
            line_width: 1,
            global_alpha: 255,
            dash: Vec::new(),
            dash_offset: 0.0,
            transform: Affine::identity(),
            clip_bounds: None,
            path: Vec::new(),
            saved: Vec::new(),
            font: "10px sans-serif".to_string(),
            font_scale: 1,
            font_family: FontFamily::Proportional,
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

    pub fn line_width(&self) -> i32 {
        self.line_width
    }

    pub fn global_alpha(&self) -> u8 {
        self.global_alpha
    }

    pub fn fill_gradient(&self) -> Option<&Gradient> {
        self.fill_gradient.as_ref()
    }

    /// Set `fillStyle` from a CSS colour; returns false when unparsed.
    pub fn set_fill_style(&mut self, value: &str) -> bool {
        match parse_color(value) {
            Some(color) => {
                self.fill_style = color;
                self.fill_gradient = None;
                true
            }
            None => false,
        }
    }

    pub fn set_fill_color(&mut self, color: Color) {
        self.fill_style = color;
        self.fill_gradient = None;
    }

    /// Use a gradient as the fill style until a colour is set.
    pub fn set_fill_gradient(&mut self, gradient: Gradient) {
        self.fill_gradient = Some(gradient);
    }

    pub fn clear_fill_gradient(&mut self) {
        self.fill_gradient = None;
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

    /// Clip to the bounding box of the current path (rectangular clip region).
    pub fn clip(&mut self) {
        let mut min_x = i32::MAX;
        let mut min_y = i32::MAX;
        let mut max_x = i32::MIN;
        let mut max_y = i32::MIN;
        for command in &self.path {
            match *command {
                PathCommand::MoveTo(x, y) | PathCommand::LineTo(x, y) => {
                    min_x = min_x.min(x);
                    min_y = min_y.min(y);
                    max_x = max_x.max(x);
                    max_y = max_y.max(y);
                }
                PathCommand::ClosePath => {}
            }
        }
        if min_x == i32::MAX {
            return;
        }
        self.intersect_clip(min_x, min_y, max_x, max_y);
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
    }

    fn apply_clip(&mut self) {
        self.canvas.set_clip_bounds(self.clip_bounds);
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

    pub fn set_line_width(&mut self, width: i32) {
        if width > 0 {
            self.line_width = width;
        }
    }

    pub fn set_global_alpha(&mut self, alpha: u8) {
        self.global_alpha = alpha;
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
        for token in trimmed.split_whitespace() {
            let token_lower = token.to_ascii_lowercase();
            let pixels = if let Some(px) = token_lower.strip_suffix("px") {
                px.trim().parse::<f32>().ok()
            } else if let Some(pt) = token_lower.strip_suffix("pt") {
                pt.trim().parse::<f32>().ok().map(|pt| pt * 96.0 / 72.0)
            } else {
                None
            };
            if let Some(px) = pixels {
                if px.is_finite() && px > 0.0 {
                    scale = Some(((px / GLYPH_HEIGHT as f32).round() as i32).clamp(1, 64));
                    break;
                }
            }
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
        text_size_styled(text, &self.text_style()).0
    }

    fn text_origin(&self, text: &str, x: i32, y: i32) -> Option<(TextStyle, i32, i32, i32, i32)> {
        if text.is_empty() {
            return None;
        }
        let style = self.text_style();
        let (width, height) = text_size_styled(text, &style);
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
        self.apply_clip();
        draw_text_styled(&mut self.canvas, bounds, text, &style, color);
    }

    /// `strokeText`: outline `text` with the current stroke style.
    pub fn stroke_text(&mut self, text: &str, x: i32, y: i32) {
        let Some((style, left, top, width, height)) = self.text_origin(text, x, y) else {
            return;
        };
        let mut mask = Canvas::new(width as u32, height as u32);
        draw_text_styled(
            &mut mask,
            Rect::new(0, 0, width, height),
            text,
            &style,
            Color::WHITE,
        );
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
        for row in 0..height {
            for column in 0..width {
                let u = sx + column * sw / width;
                let v = sy + row * sh / height;
                if u < 0 || v < 0 || u >= source_width || v >= source_height {
                    continue;
                }
                if let Some(mut color) = source.pixel(u as u32, v as u32) {
                    if color.a == 0 {
                        continue;
                    }
                    color.a = (color.a as u32 * alpha as u32 / 255) as u8;
                    self.canvas
                        .fill_rect(min_x + column, min_y + row, 1, 1, color);
                }
            }
        }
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
        let source = Canvas::from_image_data(image);
        self.draw_canvas(&source, sx, sy, sw, sh, dx, dy, dw, dh);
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
            stroke_style: self.stroke_style,
            line_width: self.line_width,
            global_alpha: self.global_alpha,
            dash: self.dash.clone(),
            dash_offset: self.dash_offset,
            transform: self.transform,
            clip_bounds: self.clip_bounds,
            font: self.font.clone(),
            font_scale: self.font_scale,
            font_family: self.font_family,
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
                self.stroke_style = state.stroke_style;
                self.line_width = state.line_width;
                self.global_alpha = state.global_alpha;
                self.dash = state.dash;
                self.dash_offset = state.dash_offset;
                self.transform = state.transform;
                self.clip_bounds = state.clip_bounds;
                self.font = state.font;
                self.font_scale = state.font_scale;
                self.font_family = state.font_family;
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
        let gradient = self.fill_gradient.clone();
        let alpha = self.global_alpha;
        self.apply_clip();
        if let Some(gradient) = gradient {
            let paint = |px: i32, py: i32| {
                let mut color = gradient.color_at(px, py);
                color.a = (color.a as u32 * alpha as u32 / 255) as u8;
                color
            };
            if self.transform.is_axis_aligned() {
                let min_x = corners.iter().map(|point| point.0).min().unwrap_or(0);
                let max_x = corners.iter().map(|point| point.0).max().unwrap_or(0);
                let min_y = corners.iter().map(|point| point.1).min().unwrap_or(0);
                let max_y = corners.iter().map(|point| point.1).max().unwrap_or(0);
                self.canvas
                    .fill_rect_paint(min_x, min_y, max_x - min_x, max_y - min_y, paint);
            } else {
                self.canvas.fill_polygon_paint(&corners, paint);
            }
            return;
        }
        let color = self.applied(self.fill_style);
        if self.transform.is_axis_aligned() {
            let min_x = corners.iter().map(|point| point.0).min().unwrap_or(0);
            let max_x = corners.iter().map(|point| point.0).max().unwrap_or(0);
            let min_y = corners.iter().map(|point| point.1).min().unwrap_or(0);
            let max_y = corners.iter().map(|point| point.1).max().unwrap_or(0);
            self.canvas
                .fill_rect(min_x, min_y, max_x - min_x, max_y - min_y, color);
        } else {
            self.canvas.fill_polygon(&corners, color);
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
            self.canvas
                .stroke_rect(min_x, min_y, max_x - min_x, max_y - min_y, color, self.line_width);
        } else {
            for index in 0..4 {
                let from = corners[index];
                let to = corners[(index + 1) % 4];
                self.canvas
                    .stroke_line(from.0, from.1, to.0, to.1, color, self.line_width);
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
        self.apply_clip();
        if let Some(gradient) = self.fill_gradient.clone() {
            let alpha = self.global_alpha;
            let paint = |px: i32, py: i32| {
                let mut color = gradient.color_at(px, py);
                color.a = (color.a as u32 * alpha as u32 / 255) as u8;
                color
            };
            for polygon in path_polygons(&self.path) {
                self.canvas.fill_polygon_paint(&polygon, paint);
            }
            return;
        }
        let color = self.applied(self.fill_style);
        for polygon in path_polygons(&self.path) {
            self.canvas.fill_polygon(&polygon, color);
        }
    }

    /// Stroke the current path.
    pub fn stroke(&mut self) {
        let color = self.applied(self.stroke_style);
        self.apply_clip();
        let mut current: Option<(i32, i32)> = None;
        let mut start: Option<(i32, i32)> = None;
        for command in &self.path {
            match *command {
                PathCommand::MoveTo(x, y) => {
                    current = Some((x, y));
                    start = Some((x, y));
                }
                PathCommand::LineTo(x, y) => {
                    if let Some((from_x, from_y)) = current {
                        self.canvas
                            .stroke_line(from_x, from_y, x, y, color, self.line_width);
                    } else {
                        start = Some((x, y));
                    }
                    current = Some((x, y));
                }
                PathCommand::ClosePath => {
                    if let (Some((from_x, from_y)), Some((start_x, start_y))) = (current, start) {
                        self.canvas
                            .stroke_line(from_x, from_y, start_x, start_y, color, self.line_width);
                        current = Some((start_x, start_y));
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
}

impl Default for CanvasHubState {
    fn default() -> CanvasHubState {
        CanvasHubState {
            next_id: 1,
            contexts: BTreeMap::new(),
        }
    }
}

/// Per-page 2D canvases with host functions and a synchronous JS shim.
#[derive(Clone, Debug, Default)]
pub struct CanvasHub {
    inner: Arc<Mutex<CanvasHubState>>,
    dirty: Arc<AtomicBool>,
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

    /// Read and clear the canvas dirty flag.
    pub fn take_dirty(&self) -> bool {
        self.dirty.swap(false, Ordering::Relaxed)
    }

    fn mark_dirty(&self) {
        self.dirty.store(true, Ordering::Relaxed);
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
            crate::hardening::guard_host(Box::new(move |args| {
                let width = u32_arg(args.first(), "canvas width")?;
                let height = u32_arg(args.get(1), "canvas height")?;
                Ok(JsValue::Number(hub.create(width, height) as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_fill_style",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let css = string_arg(args.get(1), "canvas fillStyle")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_fill_style(&css))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_stroke_style",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let width = i32_arg(args.get(1), "canvas lineWidth")?;
                hub.with_context(id, |ctx| if width > 0 { ctx.set_line_width(width.min(64)) })?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_global_alpha",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let alpha = i32_arg(args.get(1), "canvas globalAlpha")?.clamp(0, 255) as u8;
                hub.with_context(id, |ctx| ctx.set_global_alpha(alpha))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_set_line_dash",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let font = string_arg(args.get(1), "canvas font")?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.set_font(&font))?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_text_align",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let text = string_arg(args.get(1), "canvas measureText text")?;
                let width = hub.with_context(id, |ctx| ctx.measure_text(&text))?;
                Ok(JsValue::Number(width as f64))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_get_image_data",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let radians = number_arg(args.get(1), "canvas rotate angle")?;
                hub.with_context(id, |ctx| ctx.rotate(radians))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_transform",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.reset_transform())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_current_transform",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let (x, y, w, h) = rect_args(args)?;
                hub.with_context(id, |ctx| ctx.fill_rect(x, y, w, h))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_clear_rect",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let (x, y, w, h) = rect_args(args)?;
                hub.with_context(id, |ctx| ctx.clear_rect(x, y, w, h))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_stroke_rect",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let (x, y, w, h) = rect_args(args)?;
                hub.with_context(id, |ctx| ctx.stroke_rect(x, y, w, h))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_begin_path",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.begin_path())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_move_to",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.close_path())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_fill",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.fill())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_stroke",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.stroke())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_rect",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let (x, y, w, h) = rect_args(args)?;
                hub.with_context(id, |ctx| ctx.rect(x, y, w, h))?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_quadratic_curve",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.clip())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_clip_bounds",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                hub.with_context(id, |ctx| ctx.save())?;
                Ok(JsValue::Undefined)
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_restore",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(hub.with_context(id, |ctx| ctx.restore())?))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_pixel",
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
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
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let width = u32_arg(args.get(1), "canvas width")?;
                let height = u32_arg(args.get(2), "canvas height")?;
                Ok(JsValue::Bool(hub.resize(id, width, height)))
            })),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_canvas_remove",
            crate::hardening::guard_host(Box::new(move |args| {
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
        } else if (op[0] === "moveTo" || op[0] === "lineTo" || op[0] === "quadraticCurveTo" || op[0] === "bezierCurveTo") {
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
        /* An SVG elliptical arc as a canvas ellipse when it is a circle-like
           sweep; the rig uses arcs only for small rounded corners. */
        var arx = Math.abs(rx), ary = Math.abs(ry);
        if (arx > 0 && ary > 0) {
          var midx = (cx + ax) / 2, midy = (cy + ay) / 2;
          var ang = Math.atan2(ay - cy, ax - cx);
          var half = Math.sqrt(Math.pow((ax - cx) / 2, 2) + Math.pow((ay - cy) / 2, 2));
          var start = ang - Math.PI;
          var end = ang;
          if (!sweep) { start = ang; end = ang + Math.PI; }
          path.ellipse(midx, midy, arx, ary, (Number(rot) || 0) * Math.PI / 180, start, end, !sweep);
          void half; void large;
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
      _globalAlpha: 1,
      _font: "10px sans-serif",
      _textAlign: "start",
      _textBaseline: "alphabetic",
      fillRect: function (x, y, w, h) {
        __jawn_canvas_fill_rect(this._id, Number(x), Number(y), Number(w), Number(h));
      },
      clearRect: function (x, y, w, h) {
        __jawn_canvas_clear_rect(this._id, Number(x), Number(y), Number(w), Number(h));
      },
      strokeRect: function (x, y, w, h) {
        __jawn_canvas_stroke_rect(this._id, Number(x), Number(y), Number(w), Number(h));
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
      beginPath: function () { __jawn_canvas_begin_path(this._id); },
      moveTo: function (x, y) {
        __jawn_canvas_move_to(this._id, Number(x), Number(y));
      },
      lineTo: function (x, y) {
        __jawn_canvas_line_to(this._id, Number(x), Number(y));
      },
      closePath: function () { __jawn_canvas_close_path(this._id); },
      rect: function (x, y, w, h) {
        __jawn_canvas_rect(this._id, Number(x), Number(y), Number(w), Number(h));
      },
      quadraticCurveTo: function (cx, cy, x, y) {
        __jawn_canvas_quadratic_curve(
          this._id, Number(cx), Number(cy), Number(x), Number(y)
        );
      },
      bezierCurveTo: function (cx1, cy1, cx2, cy2, x, y) {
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
      },
      ellipse: function (cx, cy, rx, ry, rotation, start, end, anticlockwise) {
        __jawn_canvas_ellipse(
          this._id, Number(cx), Number(cy), Number(rx), Number(ry),
          Number(rotation), Number(start), Number(end), !!anticlockwise
        );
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
        if (path && path._jawnPath2D) { replayPath(this, path); }
        __jawn_canvas_clip(this._id);
      },
      fill: function (path, rule) {
        if (path && path._jawnPath2D) { replayPath(this, path); }
        __jawn_canvas_fill(this._id);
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
        use crate::runtime::test_support::RecordingRuntime;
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
        use crate::runtime::test_support::RecordingRuntime;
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
        context.set_line_width(1);
        assert_eq!(context.line_width(), 1);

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
        context.set_line_width(2);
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
        use crate::runtime::test_support::RecordingRuntime;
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
    fn page_canvas_wiring_exposes_the_hub() {
        use crate::runtime::test_support::RecordingRuntime;
        let page = crate::Page::parse("<canvas id=\"c\"></canvas>");
        let id = page.canvases.create(4, 4);
        assert_eq!(page.canvases.context(id).unwrap().canvas().width(), 4);
        let mut runtime = RecordingRuntime::new();
        page.install_canvas_host_functions(&mut runtime).unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_canvas_size", &[(id as f64).into()])
                .unwrap(),
            JsValue::String("[4,4]".into())
        );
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
        use crate::runtime::test_support::RecordingRuntime;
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
        let mut context = Canvas2D::new(40, 20);
        assert!(context.set_fill_style("#ffffff"));
        assert!(context.set_font("7px monospace"));
        assert_eq!(context.font(), "7px monospace");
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
        right.set_font("7px monospace");
        right.set_text_baseline("top");
        assert!(right.set_text_align("right"));
        right.fill_text("A", 10, 0);
        assert_eq!(
            right.canvas().pixel(7, 0),
            Some(Color::rgba(255, 255, 255, 255))
        );
        assert_eq!(right.canvas().pixel(2, 0), Some(Color::TRANSPARENT));

        let mut big = Canvas2D::new(40, 40);
        assert!(big.set_font("14px monospace"));
        assert_eq!(big.measure_text("A"), 10);
        assert!(!big.set_font("no size here"));

        context.save();
        assert!(context.set_font("14px monospace"));
        assert!(context.set_text_align("center"));
        assert!(context.restore());
        assert_eq!(context.font(), "7px monospace");
        assert_eq!(context.text_align(), "start");
        assert_eq!(context.text_baseline(), "top");
    }

    #[test]
    fn canvas_text_host_functions_cross_the_seam() {
        use crate::runtime::test_support::RecordingRuntime;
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
                .call_global("__jawn_canvas_font", &[id.into(), "7px monospace".into()])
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
        use crate::runtime::test_support::RecordingRuntime;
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
        use crate::runtime::test_support::RecordingRuntime;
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
                &[id.into(), "7px monospace".into()],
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
    fn canvas_draw_image_and_create_image_data_cross_the_seam() {
        use crate::runtime::test_support::RecordingRuntime;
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
}
