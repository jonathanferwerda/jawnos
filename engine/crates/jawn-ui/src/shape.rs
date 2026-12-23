//! Small dependency-free shape rasterizers.
//!
//! Shapes paint runs through `RenderTarget::fill_rect`, so they work with the
//! CPU target and the wgpu backend without adding a geometry library.

use crate::geometry::Rect;
use crate::pixel::Color;
use crate::renderer::RenderTarget;

/// Fill a rectangle with rounded corners clipped to `radius`.
pub fn rounded_rect<R: RenderTarget + ?Sized>(
    target: &mut R,
    bounds: Rect,
    radius: i32,
    color: Color,
) {
    if color.a == 0 || bounds.is_empty() {
        return;
    }
    let r = radius.clamp(0, bounds.width.min(bounds.height) / 2);
    if r <= 0 {
        target.fill_rect(bounds, color);
        return;
    }
    for row in 0..bounds.height {
        let dy = if row < r {
            r - row
        } else if row >= bounds.height - r {
            row - (bounds.height - r) + 1
        } else {
            0
        };
        let inset = if dy == 0 {
            0
        } else {
            let dy = dy as f64 - 0.5;
            let mut inset = r;
            for x in 0..r {
                let dx = (r - x) as f64 - 0.5;
                if dx * dx + dy * dy <= (r as f64) * (r as f64) {
                    inset = x;
                    break;
                }
            }
            inset
        };
        let width = bounds.width - inset * 2;
        if width > 0 {
            target.fill_rect(
                Rect::new(bounds.x + inset, bounds.y + row, width, 1),
                color,
            );
        }
    }
}

/// Fill the ellipse inscribed in `bounds` (a circle when the bounds are square).
pub fn ellipse<R: RenderTarget + ?Sized>(
    target: &mut R,
    bounds: Rect,
    color: Color,
) {
    if color.a == 0 || bounds.is_empty() {
        return;
    }
    let rx = bounds.width as f64 / 2.0;
    let ry = bounds.height as f64 / 2.0;
    for row in 0..bounds.height {
        let cy = (row as f64 + 0.5 - ry) / ry;
        let inside = 1.0 - cy * cy;
        if inside < 0.0 {
            continue;
        }
        let dx = rx * inside.sqrt();
        let x0 = (rx - dx).round() as i32;
        let x1 = (rx + dx).round() as i32;
        let x0 = x0.clamp(0, bounds.width);
        let x1 = x1.clamp(x0, bounds.width);
        if x1 > x0 {
            target.fill_rect(
                Rect::new(bounds.x + x0, bounds.y + row, x1 - x0, 1),
                color,
            );
        }
    }
}

/// Fill a circle inscribed in `bounds`.
pub fn circle<R: RenderTarget + ?Sized>(
    target: &mut R,
    bounds: Rect,
    color: Color,
) {
    ellipse(target, bounds, color);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pixel::FrameBuffer;

    #[test]
    fn rounded_rect_clips_corners_but_keeps_the_middle() {
        let mut frame = FrameBuffer::new(12, 12);
        rounded_rect(
            &mut frame,
            Rect::new(0, 0, 12, 12),
            4,
            Color::WHITE,
        );
        assert_eq!(frame.pixel(0, 0), Color::TRANSPARENT);
        assert_eq!(frame.pixel(6, 6), Color::WHITE);
        assert_eq!(frame.pixel(11, 11), Color::TRANSPARENT);
        assert_eq!(frame.pixel(5, 0), Color::WHITE);
    }

    #[test]
    fn zero_radius_is_a_plain_rectangle() {
        let mut frame = FrameBuffer::new(4, 4);
        rounded_rect(&mut frame, Rect::new(1, 1, 2, 2), 0, Color::RED);
        assert_eq!(frame.pixel(1, 1), Color::RED);
        assert_eq!(frame.pixel(2, 2), Color::RED);
        assert_eq!(frame.pixel(0, 0), Color::TRANSPARENT);
    }

    #[test]
    fn circle_leaves_the_bounding_corners_empty() {
        let mut frame = FrameBuffer::new(10, 10);
        circle(&mut frame, Rect::new(0, 0, 10, 10), Color::WHITE);
        assert_eq!(frame.pixel(0, 0), Color::TRANSPARENT);
        assert_eq!(frame.pixel(5, 5), Color::WHITE);
        assert_eq!(frame.pixel(9, 0), Color::TRANSPARENT);
    }
}
