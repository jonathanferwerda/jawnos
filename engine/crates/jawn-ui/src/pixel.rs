//! Colour and the software fallback target.
//!
//! The first B slice paints filled rectangles into an RGBA buffer. The GPU
//! backend will use the same scene and damage records; this buffer keeps the
//! model testable on a machine with no GPU and is the CPU fallback.

use crate::geometry::Rect;

/// A straight-alpha RGBA colour.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Color {
    pub r: u8,
    pub g: u8,
    pub b: u8,
    pub a: u8,
}

impl Color {
    pub const TRANSPARENT: Color = Color {
        r: 0,
        g: 0,
        b: 0,
        a: 0,
    };
    pub const WHITE: Color = Color {
        r: 255,
        g: 255,
        b: 255,
        a: 255,
    };
    pub const BLACK: Color = Color {
        r: 0,
        g: 0,
        b: 0,
        a: 255,
    };
    pub const RED: Color = Color {
        r: 255,
        g: 0,
        b: 0,
        a: 255,
    };

    pub const fn rgba(r: u8, g: u8, b: u8, a: u8) -> Color {
        Color { r, g, b, a }
    }

    /// Source-over compositing of `self` on top of `dst`.
    pub fn blend_over(self, dst: Color) -> Color {
        let sa = self.a as u32;
        if sa == 0 {
            return dst;
        }
        if sa == 255 {
            return self;
        }
        let da = dst.a as u32;
        let inv = 255 - sa;
        let out_a = sa + (da * inv + 127) / 255;
        if out_a == 0 {
            return Color::TRANSPARENT;
        }
        let channel = |s: u8, d: u8| -> u8 {
            let s = s as u32 * sa;
            let d = d as u32 * da * inv / 255;
            ((s + d + out_a / 2) / out_a).min(255) as u8
        };
        Color {
            r: channel(self.r, dst.r),
            g: channel(self.g, dst.g),
            b: channel(self.b, dst.b),
            a: out_a as u8,
        }
    }
}

/// A CPU RGBA target in physical pixels.
#[derive(Clone, Debug)]
pub struct FrameBuffer {
    width: u32,
    height: u32,
    pixels: Vec<Color>,
}

impl FrameBuffer {
    pub fn new(width: u32, height: u32) -> FrameBuffer {
        let len = width as usize * height as usize;
        FrameBuffer {
            width,
            height,
            pixels: vec![Color::TRANSPARENT; len],
        }
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    /// Read a pixel; coordinates outside the buffer read as transparent.
    pub fn pixel(&self, x: i32, y: i32) -> Color {
        if x < 0 || y < 0 || x >= self.width as i32 || y >= self.height as i32 {
            return Color::TRANSPARENT;
        }
        self.pixels[y as usize * self.width as usize + x as usize]
    }

    fn set_pixel(&mut self, x: i32, y: i32, color: Color) {
        if x < 0 || y < 0 || x >= self.width as i32 || y >= self.height as i32 {
            return;
        }
        let index = y as usize * self.width as usize + x as usize;
        self.pixels[index] = color.blend_over(self.pixels[index]);
    }

    /// Fill the whole buffer with one colour, replacing its contents.
    pub fn clear(&mut self, color: Color) {
        for pixel in &mut self.pixels {
            *pixel = color;
        }
    }

    /// Replace the intersection of `rect` and the buffer with one colour.
    pub fn clear_rect(&mut self, rect: Rect, color: Color) {
        let clipped = rect.intersect(Rect::new(
            0,
            0,
            self.width as i32,
            self.height as i32,
        ));
        if clipped.is_empty() {
            return;
        }
        for y in clipped.y..clipped.bottom() {
            for x in clipped.x..clipped.right() {
                let index = y as usize * self.width as usize + x as usize;
                self.pixels[index] = color;
            }
        }
    }

    /// Replace every pixel from an explicitly ordered RGBA slice.
    pub fn copy_pixels(&mut self, pixels: &[Color]) -> bool {
        if pixels.len() != self.pixels.len() {
            return false;
        }
        self.pixels.copy_from_slice(pixels);
        true
    }

    /// Fill the intersection of `rect` and the buffer, source-over.
    pub fn fill_rect(&mut self, rect: Rect, color: Color) {
        let clipped = rect.intersect(Rect::new(
            0,
            0,
            self.width as i32,
            self.height as i32,
        ));
        if clipped.is_empty() || color.a == 0 {
            return;
        }
        for y in clipped.y..clipped.bottom() {
            for x in clipped.x..clipped.right() {
                self.set_pixel(x, y, color);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opaque_fill_replaces_and_clips() {
        let mut fb = FrameBuffer::new(4, 4);
        fb.fill_rect(Rect::new(-1, -1, 3, 3), Color::RED);
        assert_eq!(fb.pixel(0, 0), Color::RED);
        assert_eq!(fb.pixel(2, 2), Color::TRANSPARENT);
        assert_eq!(fb.pixel(-1, 0), Color::TRANSPARENT);
    }

    #[test]
    fn half_alpha_blends_over_the_target() {
        let mut fb = FrameBuffer::new(2, 1);
        fb.clear(Color::WHITE);
        fb.fill_rect(Rect::new(0, 0, 2, 1), Color::rgba(0, 0, 0, 128));
        let blended = fb.pixel(0, 0);
        assert!(blended.r > 120 && blended.r < 135, "got {:?}", blended);
        assert_eq!(blended.a, 255);
    }

    #[test]
    fn clear_rect_replaces_only_the_clipped_region() {
        let mut fb = FrameBuffer::new(4, 4);
        fb.clear(Color::WHITE);
        fb.clear_rect(Rect::new(1, 1, 2, 2), Color::RED);
        assert_eq!(fb.pixel(1, 1), Color::RED);
        assert_eq!(fb.pixel(2, 2), Color::RED);
        assert_eq!(fb.pixel(0, 0), Color::WHITE);
        assert_eq!(fb.pixel(3, 3), Color::WHITE);
        fb.clear_rect(Rect::new(-2, -2, 4, 4), Color::TRANSPARENT);
        assert_eq!(fb.pixel(0, 0), Color::TRANSPARENT);
        assert_eq!(fb.pixel(1, 1), Color::TRANSPARENT);
        assert_eq!(fb.pixel(2, 2), Color::RED);
    }

    #[test]
    fn copy_pixels_replaces_the_whole_target() {
        let mut fb = FrameBuffer::new(2, 1);
        assert!(fb.copy_pixels(&[Color::RED, Color::WHITE]));
        assert_eq!(fb.pixel(0, 0), Color::RED);
        assert_eq!(fb.pixel(1, 0), Color::WHITE);
        assert!(!fb.copy_pixels(&[Color::RED]), "wrong length is refused");
        assert_eq!(fb.pixel(0, 0), Color::RED);
    }
}
