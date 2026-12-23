//! Map a painted `FrameBuffer` to a Wayland `wl_shm` buffer.
//!
//! The compositor stays C/wlroots and composites the surfaces; this module is
//! the client-side mapping the Wayland adapter (feature `wayland`) uses. It is
//! dependency-free so the pixel layout and damage clipping are testable on any
//! machine.

use crate::geometry::Rect;
use crate::pixel::{Color, FrameBuffer};

const BYTES_PER_PIXEL: u32 = 4;

/// One tightly packed `WL_SHM_FORMAT_ARGB8888` buffer, native endian.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ShmBuffer {
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub bytes: Vec<u8>,
}

impl ShmBuffer {
    /// Build a buffer from one CPU target. Colours are premultiplied for the
    /// Wayland ARGB8888 format.
    pub fn from_frame(frame: &FrameBuffer) -> ShmBuffer {
        let width = frame.width();
        let height = frame.height();
        let stride = width * BYTES_PER_PIXEL;
        let mut bytes = vec![0u8; stride as usize * height as usize];
        for y in 0..height {
            for x in 0..width {
                let color = frame.pixel(x as i32, y as i32);
                let offset = (y * stride + x * BYTES_PER_PIXEL) as usize;
                bytes[offset..offset + 4].copy_from_slice(&argb_word(color).to_ne_bytes());
            }
        }
        ShmBuffer {
            width,
            height,
            stride,
            bytes,
        }
    }

    /// Byte size of the pool this buffer needs.
    pub fn byte_len(&self) -> usize {
        self.stride as usize * self.height as usize
    }
}

/// One ARGB8888 word (`A` in the high byte) from a straight-alpha colour.
pub fn argb_word(color: Color) -> u32 {
    let a = color.a as u32;
    let r = (color.r as u32 * a + 127) / 255;
    let g = (color.g as u32 * a + 127) / 255;
    let b = (color.b as u32 * a + 127) / 255;
    (a << 24) | (r << 16) | (g << 8) | b
}

/// Clip a damage rectangle to the buffer size, or `Rect::EMPTY` when outside.
pub fn clip_damage(damage: Rect, width: u32, height: u32) -> Rect {
    damage.intersect(Rect::new(0, 0, width as i32, height as i32))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_maps_to_argb8888_with_stride() {
        let mut frame = FrameBuffer::new(2, 1);
        frame.fill_rect(Rect::new(0, 0, 1, 1), Color::rgba(255, 0, 0, 255));
        frame.fill_rect(Rect::new(1, 0, 1, 1), Color::rgba(0, 0, 255, 128));
        let buffer = ShmBuffer::from_frame(&frame);
        assert_eq!(buffer.width, 2);
        assert_eq!(buffer.height, 1);
        assert_eq!(buffer.stride, 8);
        assert_eq!(buffer.byte_len(), 8);
        // First pixel: opaque red -> 0xFFRRGGBB.
        let first = u32::from_ne_bytes(buffer.bytes[0..4].try_into().unwrap());
        assert_eq!(first, 0xFFFF0000);
        // Second pixel: half alpha, premultiplied blue.
        let second = u32::from_ne_bytes(buffer.bytes[4..8].try_into().unwrap());
        assert_eq!(second & 0xFF00_0000, 0x8000_0000);
        assert_eq!(second & 0x00FF_0000, 0);
        assert!(second & 0x0000_00FF >= 127);
    }

    #[test]
    fn damage_is_clipped_to_the_buffer() {
        assert_eq!(clip_damage(Rect::new(2, 2, 5, 5), 4, 4), Rect::new(2, 2, 2, 2));
        assert!(clip_damage(Rect::new(10, 10, 2, 2), 4, 4).is_empty());
    }
}
