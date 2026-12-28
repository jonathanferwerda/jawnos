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
    rounded_rect_corners(target, bounds, [radius; 4], color);
}

/// Fill a rectangle with per-corner radii in the order
/// `[top-left, top-right, bottom-right, bottom-left]`.
pub fn rounded_rect_corners<R: RenderTarget + ?Sized>(
    target: &mut R,
    bounds: Rect,
    radii: [i32; 4],
    color: Color,
) {
    if color.a == 0 || bounds.is_empty() {
        return;
    }
    let max_radius = bounds.width.min(bounds.height) / 2;
    let radii = [
        radii[0].clamp(0, max_radius),
        radii[1].clamp(0, max_radius),
        radii[2].clamp(0, max_radius),
        radii[3].clamp(0, max_radius),
    ];
    let [tl, tr, br, bl] = radii;
    if tl <= 0 && tr <= 0 && br <= 0 && bl <= 0 {
        target.fill_rect(bounds, color);
        return;
    }
    for row in 0..bounds.height {
        let left_inset = if row < tl {
            corner_inset(tl, tl - row)
        } else if row >= bounds.height - bl {
            corner_inset(bl, row - (bounds.height - bl) + 1)
        } else {
            0
        };
        let right_inset = if row < tr {
            corner_inset(tr, tr - row)
        } else if row >= bounds.height - br {
            corner_inset(br, row - (bounds.height - br) + 1)
        } else {
            0
        };
        let width = bounds.width - left_inset - right_inset;
        if width > 0 {
            target.fill_rect(
                Rect::new(bounds.x + left_inset, bounds.y + row, width, 1),
                color,
            );
        }
    }
}

/// Horizontal insets `(left, right)` of a rounded rectangle at `row` (0-based
/// from `bounds.y`), with the corner radii clamped to half the shorter side.
pub fn rounded_row_insets(bounds: Rect, radii: [i32; 4], row: i32) -> (i32, i32) {
    let max_radius = bounds.width.min(bounds.height) / 2;
    let tl = radii[0].clamp(0, max_radius);
    let tr = radii[1].clamp(0, max_radius);
    let br = radii[2].clamp(0, max_radius);
    let bl = radii[3].clamp(0, max_radius);
    if tl <= 0 && tr <= 0 && br <= 0 && bl <= 0 {
        return (0, 0);
    }
    let left_inset = if row < tl {
        corner_inset(tl, tl - row)
    } else if row >= bounds.height - bl {
        corner_inset(bl, row - (bounds.height - bl) + 1)
    } else {
        0
    };
    let right_inset = if row < tr {
        corner_inset(tr, tr - row)
    } else if row >= bounds.height - br {
        corner_inset(br, row - (bounds.height - br) + 1)
    } else {
        0
    };
    (left_inset, right_inset)
}

fn corner_inset(radius: i32, dy: i32) -> i32 {
    if radius <= 0 || dy <= 0 {
        return 0;
    }
    let dy = dy as f64 - 0.5;
    for x in 0..radius {
        let dx = (radius - x) as f64 - 0.5;
        if dx * dx + dy * dy <= (radius as f64) * (radius as f64) {
            return x;
        }
    }
    radius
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
    fn rounded_rect_corners_round_each_corner_independently() {
        let mut frame = FrameBuffer::new(12, 12);
        rounded_rect_corners(
            &mut frame,
            Rect::new(0, 0, 12, 12),
            [4, 0, 0, 0],
            Color::WHITE,
        );
        assert_eq!(frame.pixel(0, 0), Color::TRANSPARENT, "rounded top-left");
        assert_eq!(frame.pixel(11, 0), Color::WHITE, "square top-right");
        assert_eq!(frame.pixel(0, 11), Color::WHITE, "square bottom-left");
        assert_eq!(frame.pixel(11, 11), Color::WHITE, "square bottom-right");
        assert_eq!(frame.pixel(6, 6), Color::WHITE);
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
