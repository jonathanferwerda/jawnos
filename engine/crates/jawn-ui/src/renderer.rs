//! Render backends: the small target contract the retained scene paints into.
//!
//! The CPU `FrameBuffer` implements it today; the optional wgpu backend and a
//! Wayland buffer presenter consume the same scene and damage records. Keeping
//! this trait tiny lets a host pick a backend without the scene knowing about
//! GPU APIs or platform surfaces.

use crate::geometry::Rect;
use crate::pixel::{Color, FrameBuffer};

/// A surface the retained scene can paint one frame into.
pub trait RenderTarget {
    /// Clear the target to a solid colour before the nodes are painted.
    fn clear(&mut self, color: Color);
    /// Replace the pixels inside `rect` with a solid colour, clipped to the
    /// target. Used by damage-clipped painting so pixels outside the damage
    /// keep the previous frame.
    fn clear_rect(&mut self, rect: Rect, color: Color);
    /// Paint one filled rectangle, clipped to the target.
    fn fill_rect(&mut self, rect: Rect, color: Color);
}

impl RenderTarget for FrameBuffer {
    fn clear(&mut self, color: Color) {
        FrameBuffer::clear(self, color);
    }

    fn clear_rect(&mut self, rect: Rect, color: Color) {
        FrameBuffer::clear_rect(self, rect, color);
    }

    fn fill_rect(&mut self, rect: Rect, color: Color) {
        FrameBuffer::fill_rect(self, rect, color);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scene::{Node, Scene};

    #[derive(Default)]
    struct RecordingTarget {
        clears: usize,
        cleared_rects: Vec<(Rect, Color)>,
        rects: Vec<(Rect, Color)>,
    }

    impl RenderTarget for RecordingTarget {
        fn clear(&mut self, _color: Color) {
            self.clears += 1;
        }

        fn clear_rect(&mut self, rect: Rect, color: Color) {
            self.cleared_rects.push((rect, color));
        }

        fn fill_rect(&mut self, rect: Rect, color: Color) {
            self.rects.push((rect, color));
        }
    }

    #[test]
    fn a_scene_paints_through_any_render_target() {
        let mut scene = Scene::new();
        let rect = Rect::new(1, 2, 3, 4);
        scene.insert(Node::fill(rect, Color::RED));
        let mut target = RecordingTarget::default();
        assert!(scene.render(&mut target));
        assert_eq!(target.clears, 1);
        assert_eq!(target.rects, vec![(rect, Color::RED)]);
        assert!(!scene.needs_frame());
        assert!(!scene.render(&mut target), "an idle scene paints nothing");
    }

    #[test]
    fn paint_damage_clips_through_the_render_target() {
        let mut scene = Scene::new();
        scene.insert(Node::fill(Rect::new(0, 0, 10, 10), Color::RED));
        let mut target = RecordingTarget::default();
        scene.paint_damage(&mut target, Rect::new(2, 2, 3, 3));
        assert_eq!(target.clears, 0);
        assert_eq!(
            target.cleared_rects,
            vec![(Rect::new(2, 2, 3, 3), Color::TRANSPARENT)]
        );
        assert_eq!(target.rects, vec![(Rect::new(2, 2, 3, 3), Color::RED)]);
    }
}
