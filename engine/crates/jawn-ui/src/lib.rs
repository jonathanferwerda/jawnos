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
mod host;
mod pixel;
mod renderer;
mod scene;
mod wayland_buffer;

#[cfg(feature = "gpu")]
mod gpu;
#[cfg(feature = "wayland")]
mod wayland;

pub use geometry::{Point, Rect, Size};
pub use host::Host;
pub use pixel::{Color, FrameBuffer};
pub use renderer::RenderTarget;
pub use scene::{Node, NodeId, Scene};
pub use wayland_buffer::{argb_word, clip_damage, ShmBuffer};

#[cfg(feature = "gpu")]
pub use gpu::GpuRenderer;
#[cfg(feature = "wayland")]
pub use wayland::{WaylandHost, WaylandWindow};
