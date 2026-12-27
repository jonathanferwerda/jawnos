//! Geometry for the retained scene, in physical pixels.
//!
//! The engine speaks integer output pixels at the host boundary so the same
//! scene can be rendered by the software fallback and, later, by a wgpu
//! backend. Layout and scale happen above this layer.

/// A point in output pixels.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Point {
    pub x: i32,
    pub y: i32,
}

/// A width and height in output pixels.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Size {
    pub width: i32,
    pub height: i32,
}

/// A 2D affine transform in output pixels, stored in thousandths so scene
/// nodes stay `Copy + Eq`: `x' = (a*x + c*y)/1000 + e/1000`, same for `y'`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Affine2D {
    pub a: i32,
    pub b: i32,
    pub c: i32,
    pub d: i32,
    pub e: i32,
    pub f: i32,
}

impl Affine2D {
    pub const IDENTITY: Affine2D = Affine2D {
        a: 1000,
        b: 0,
        c: 0,
        d: 1000,
        e: 0,
        f: 0,
    };

    pub const fn translate(dx: i32, dy: i32) -> Affine2D {
        Affine2D {
            a: 1000,
            b: 0,
            c: 0,
            d: 1000,
            e: dx.saturating_mul(1000),
            f: dy.saturating_mul(1000),
        }
    }

    pub const fn scale(sx_milli: i32, sy_milli: i32) -> Affine2D {
        Affine2D {
            a: sx_milli,
            b: 0,
            c: 0,
            d: sy_milli,
            e: 0,
            f: 0,
        }
    }

    pub fn rotate(deg_milli: i32) -> Affine2D {
        let radians = (deg_milli as f64 / 1000.0).to_radians();
        let (sin, cos) = (radians.sin(), radians.cos());
        Affine2D {
            a: (cos * 1000.0).round() as i32,
            b: (sin * 1000.0).round() as i32,
            c: (-sin * 1000.0).round() as i32,
            d: (cos * 1000.0).round() as i32,
            e: 0,
            f: 0,
        }
    }

    /// Matrix product `self * other`: `other` applies first, then `self`.
    pub fn multiply(self, other: Affine2D) -> Affine2D {
        let div = |value: i64| -> i32 { (value as f64 / 1000.0).round() as i32 };
        Affine2D {
            a: div(self.a as i64 * other.a as i64 + self.c as i64 * other.b as i64),
            b: div(self.b as i64 * other.a as i64 + self.d as i64 * other.b as i64),
            c: div(self.a as i64 * other.c as i64 + self.c as i64 * other.d as i64),
            d: div(self.b as i64 * other.c as i64 + self.d as i64 * other.d as i64),
            e: div(self.a as i64 * other.e as i64 + self.c as i64 * other.f as i64)
                + self.e,
            f: div(self.b as i64 * other.e as i64 + self.d as i64 * other.f as i64)
                + self.f,
        }
    }

    /// Apply the transform to a point in pixels.
    pub fn apply(&self, x: f64, y: f64) -> (f64, f64) {
        let px = (self.a as f64 * x + self.c as f64 * y) / 1000.0 + self.e as f64 / 1000.0;
        let py = (self.b as f64 * x + self.d as f64 * y) / 1000.0 + self.f as f64 / 1000.0;
        (px, py)
    }

    pub fn invert(&self) -> Option<Affine2D> {
        let a = self.a as f64 / 1000.0;
        let b = self.b as f64 / 1000.0;
        let c = self.c as f64 / 1000.0;
        let d = self.d as f64 / 1000.0;
        let det = a * d - b * c;
        if det.abs() < 1e-9 {
            return None;
        }
        let ia = d / det;
        let ib = -b / det;
        let ic = -c / det;
        let id = a / det;
        let e = self.e as f64 / 1000.0;
        let f = self.f as f64 / 1000.0;
        let ie = -(ia * e + ic * f);
        let iff = -(ib * e + id * f);
        Some(Affine2D {
            a: (ia * 1000.0).round() as i32,
            b: (ib * 1000.0).round() as i32,
            c: (ic * 1000.0).round() as i32,
            d: (id * 1000.0).round() as i32,
            e: (ie * 1000.0).round() as i32,
            f: (iff * 1000.0).round() as i32,
        })
    }

    pub fn is_identity(&self) -> bool {
        *self == Affine2D::IDENTITY
    }

    pub fn is_axis_aligned(&self) -> bool {
        self.b == 0 && self.c == 0
    }

    /// The smallest axis-aligned rectangle covering the transformed `rect`.
    pub fn map_rect(&self, rect: Rect) -> Rect {
        if rect.is_empty() {
            return Rect::EMPTY;
        }
        let corners = [
            self.apply(rect.x as f64, rect.y as f64),
            self.apply(rect.right() as f64, rect.y as f64),
            self.apply(rect.right() as f64, rect.bottom() as f64),
            self.apply(rect.x as f64, rect.bottom() as f64),
        ];
        let mut min_x = f64::INFINITY;
        let mut min_y = f64::INFINITY;
        let mut max_x = f64::NEG_INFINITY;
        let mut max_y = f64::NEG_INFINITY;
        for (x, y) in corners {
            min_x = min_x.min(x);
            min_y = min_y.min(y);
            max_x = max_x.max(x);
            max_y = max_y.max(y);
        }
        let left = min_x.floor() as i32;
        let top = min_y.floor() as i32;
        let right = max_x.ceil() as i32;
        let bottom = max_y.ceil() as i32;
        Rect::new(left, top, right - left, bottom - top)
    }

    /// Compose a translation on the left (`T(dx, dy) * self`).
    pub fn translated(&self, dx: i32, dy: i32) -> Affine2D {
        Affine2D {
            e: self.e.saturating_add(dx.saturating_mul(1000)),
            f: self.f.saturating_add(dy.saturating_mul(1000)),
            ..*self
        }
    }

    /// Adjust for coordinates shifted by `(dx, dy)` on the right:
    /// `T(dx, dy) * self * T(-dx, -dy)`.
    pub fn conjugated_shift(&self, dx: i32, dy: i32) -> Affine2D {
        let e = self.e as i64 + dx as i64 * 1000
            - self.a as i64 * dx as i64
            - self.c as i64 * dy as i64;
        let f = self.f as i64 + dy as i64 * 1000
            - self.b as i64 * dx as i64
            - self.d as i64 * dy as i64;
        Affine2D {
            e: e.clamp(i32::MIN as i64, i32::MAX as i64) as i32,
            f: f.clamp(i32::MIN as i64, i32::MAX as i64) as i32,
            ..*self
        }
    }
}

/// A rectangle in output pixels. The right and bottom edges are exclusive.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
}

impl Rect {
    /// An empty rectangle at the origin.
    pub const EMPTY: Rect = Rect {
        x: 0,
        y: 0,
        width: 0,
        height: 0,
    };

    /// Build a rectangle, clamping negative extents to empty.
    pub const fn new(x: i32, y: i32, width: i32, height: i32) -> Rect {
        Rect {
            x,
            y,
            width: if width < 0 { 0 } else { width },
            height: if height < 0 { 0 } else { height },
        }
    }

    /// True when the rectangle covers no pixels.
    pub const fn is_empty(&self) -> bool {
        self.width <= 0 || self.height <= 0
    }

    /// The exclusive right edge.
    pub const fn right(&self) -> i32 {
        self.x.saturating_add(self.width)
    }

    /// The exclusive bottom edge.
    pub const fn bottom(&self) -> i32 {
        self.y.saturating_add(self.height)
    }

    /// True when `(x, y)` is inside the rectangle.
    pub const fn contains(&self, x: i32, y: i32) -> bool {
        x >= self.x && x < self.right() && y >= self.y && y < self.bottom()
    }

    /// The smallest rectangle covering both inputs. Empty inputs are ignored.
    pub fn union(&self, other: Rect) -> Rect {
        if self.is_empty() {
            return other;
        }
        if other.is_empty() {
            return *self;
        }
        let x = self.x.min(other.x);
        let y = self.y.min(other.y);
        let right = self.right().max(other.right());
        let bottom = self.bottom().max(other.bottom());
        Rect::new(x, y, right - x, bottom - y)
    }

    /// The overlap of both rectangles, or `Rect::EMPTY` when they miss.
    pub fn intersect(&self, other: Rect) -> Rect {
        if self.is_empty() || other.is_empty() {
            return Rect::EMPTY;
        }
        let x = self.x.max(other.x);
        let y = self.y.max(other.y);
        let right = self.right().min(other.right());
        let bottom = self.bottom().min(other.bottom());
        if right <= x || bottom <= y {
            Rect::EMPTY
        } else {
            Rect::new(x, y, right - x, bottom - y)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn union_ignores_empty_rectangles() {
        let a = Rect::new(10, 20, 30, 40);
        assert_eq!(Rect::EMPTY.union(a), a);
        assert_eq!(a.union(Rect::EMPTY), a);
    }

    #[test]
    fn union_covers_both_rectangles() {
        let a = Rect::new(10, 10, 20, 20);
        let b = Rect::new(50, 30, 10, 10);
        assert_eq!(a.union(b), Rect::new(10, 10, 50, 30));
    }

    #[test]
    fn intersect_clips_to_overlap_or_empty() {
        let a = Rect::new(0, 0, 10, 10);
        let b = Rect::new(5, 5, 10, 10);
        assert_eq!(a.intersect(b), Rect::new(5, 5, 5, 5));
        let c = Rect::new(20, 20, 10, 10);
        assert!(a.intersect(c).is_empty());
    }

    #[test]
    fn contains_uses_exclusive_edges() {
        let r = Rect::new(2, 3, 4, 5);
        assert!(r.contains(2, 3));
        assert!(r.contains(5, 7));
        assert!(!r.contains(6, 7));
        assert!(!r.contains(2, 8));
    }
}
