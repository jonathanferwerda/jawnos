//! The JawnOS UI engine spine (B checkpoint).
//!
//! This crate is the language- and platform-neutral core under the
//! compositor-backed engine: a retained scene of filled rectangles, damage
//! tracking, idle detection and a CPU fallback target. Platform hosts
//! (Wayland/buffer provider, Android SurfaceView/JNI), text, images, input and
//! a wgpu renderer land as later slices; the model and its tests stay free of
//! wlroots, Qt, WebKit and JNI so they run on every machine.
//!
//! The long-term A target is a JawnOS-owned web engine for the current
//! HTML/CSS/JS WebUI; B is the checkpoint that proves the engine spine on the
//! table, laptop and phone first. See `docs/compositor-backed-engine.md`.

mod geometry;
mod pixel;
mod scene;

pub use geometry::{Point, Rect, Size};
pub use pixel::{Color, FrameBuffer};
pub use scene::{Node, NodeId, Scene};
