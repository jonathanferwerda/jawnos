//! The runnable engine host: one retained scene, one frame target and
//! damage-driven frames.
//!
//! `Host` owns the scene and the CPU framebuffer. A platform presenter (the
//! optional `wayland` feature's `WaylandHost`, or the Android adapter later)
//! calls `render()` only when the scene is dirty and presents only the returned
//! damage rectangle. When the scene is idle, `render()` returns `None` and no
//! frame is produced.

use crate::geometry::{Rect, Size};
use crate::pixel::FrameBuffer;
use crate::scene::Scene;

#[cfg(feature = "gpu")]
use crate::gpu::GpuRenderer;

/// One engine host: the retained scene plus its rendered frame.
pub struct Host {
    scene: Scene,
    frame: FrameBuffer,
    width: u32,
    height: u32,
    frames: u64,
    #[cfg(feature = "gpu")]
    gpu: Option<GpuRenderer>,
    #[cfg(feature = "gpu")]
    gpu_checked: bool,
}

impl Host {
    pub fn new(width: u32, height: u32) -> Host {
        Host {
            scene: Scene::new(),
            frame: FrameBuffer::new(width, height),
            width,
            height,
            frames: 0,
            #[cfg(feature = "gpu")]
            gpu: None,
            #[cfg(feature = "gpu")]
            gpu_checked: false,
        }
    }

    pub fn scene(&self) -> &Scene {
        &self.scene
    }

    pub fn scene_mut(&mut self) -> &mut Scene {
        &mut self.scene
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn size(&self) -> Size {
        Size {
            width: self.width as i32,
            height: self.height as i32,
        }
    }

    pub fn frame(&self) -> &FrameBuffer {
        &self.frame
    }

    /// Count of frames the host has actually painted (not idle polls).
    pub fn frame_count(&self) -> u64 {
        self.frames
    }

    /// True when the scene has damage waiting for `render()`.
    pub fn needs_frame(&self) -> bool {
        self.scene.needs_frame()
    }

    /// Resize the target and request a full redraw; false when unchanged.
    pub fn resize(&mut self, width: u32, height: u32) -> bool {
        if width == 0 || height == 0 || (width == self.width && height == self.height) {
            return false;
        }
        self.width = width;
        self.height = height;
        self.frame = FrameBuffer::new(width, height);
        #[cfg(feature = "gpu")]
        {
            self.gpu = None;
            self.gpu_checked = false;
        }
        self.scene
            .invalidate(Rect::new(0, 0, width as i32, height as i32));
        true
    }

    /// Render one frame if the scene changed, returning its damage rectangle.
    ///
    /// `None` means the scene is idle and the presenter must not commit a frame.
    pub fn render(&mut self) -> Option<Rect> {
        let damage = self.scene.take_damage()?;
        self.paint();
        self.frames += 1;
        Some(damage)
    }

    fn paint(&mut self) {
        #[cfg(feature = "gpu")]
        {
            if !self.gpu_checked {
                self.gpu_checked = true;
                self.gpu = GpuRenderer::new(self.width, self.height);
            }
            let painted = match self.gpu.as_mut() {
                Some(gpu) => gpu.paint_into(&self.scene, &mut self.frame),
                None => false,
            };
            if painted {
                return;
            }
            self.gpu = None;
        }
        self.scene.paint(&mut self.frame);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pixel::Color;
    use crate::scene::Node;

    #[test]
    fn host_renders_only_changed_frames() {
        let mut host = Host::new(16, 12);
        assert!(!host.needs_frame());
        assert_eq!(host.render(), None, "a fresh host is idle");

        let id = host
            .scene_mut()
            .insert(Node::fill(Rect::new(2, 2, 4, 4), Color::RED));
        assert!(host.needs_frame());
        assert_eq!(host.render(), Some(Rect::new(2, 2, 4, 4)));
        assert_eq!(host.frame_count(), 1);
        assert_eq!(host.frame().pixel(2, 2), Color::RED);
        assert_eq!(host.frame().pixel(8, 8), Color::TRANSPARENT);
        assert!(!host.needs_frame());
        assert_eq!(host.render(), None, "an idle host produces no frame");
        assert_eq!(host.frame_count(), 1);

        host.scene_mut()
            .replace(id, Node::fill(Rect::new(6, 4, 4, 4), Color::WHITE));
        assert_eq!(host.render(), Some(Rect::new(2, 2, 8, 6)));
        assert_eq!(host.frame_count(), 2);
        assert_eq!(host.frame().pixel(2, 2), Color::TRANSPARENT);
        assert_eq!(host.frame().pixel(6, 4), Color::WHITE);
    }

    #[test]
    fn resizing_rebuilds_the_target_and_requests_a_full_frame() {
        let mut host = Host::new(8, 8);
        host.scene_mut()
            .insert(Node::fill(Rect::new(1, 1, 2, 2), Color::RED));
        assert!(host.render().is_some());

        assert!(!host.resize(8, 8), "unchanged size is a no-op");
        assert!(!host.resize(0, 4), "zero dimensions are refused");
        assert!(host.resize(20, 10));
        assert_eq!((host.width(), host.height()), (20, 10));
        assert_eq!(host.frame().width(), 20);
        assert_eq!(host.frame().height(), 10);
        assert_eq!(
            host.render(),
            Some(Rect::new(0, 0, 20, 10)),
            "resize damages the whole new target"
        );
        assert_eq!(host.frame().pixel(1, 1), Color::RED);
        assert_eq!(host.frame().pixel(19, 9), Color::TRANSPARENT);
        assert_eq!(host.render(), None);
    }

    #[cfg(feature = "gpu")]
    #[test]
    fn host_paints_through_gpu_when_an_adapter_is_available() {
        let mut host = Host::new(16, 16);
        host.scene_mut()
            .insert(Node::fill(Rect::new(2, 2, 4, 4), Color::RED));
        assert!(host.render().is_some());
        assert_eq!(host.frame().pixel(2, 2), Color::RED);
        assert_eq!(host.frame().pixel(8, 8), Color::TRANSPARENT);
    }
}
