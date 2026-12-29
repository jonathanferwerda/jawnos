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

mod bridge;
mod clock;
mod coordinator;
mod cursor;
mod geometry;
mod host;
mod image;
mod input;
mod json;
mod pixel;
mod protocol;
mod renderer;
mod scene;
mod screen_mode;
mod shape;
mod text;
mod wayland_buffer;

#[cfg(feature = "android")]
mod android;
#[cfg(all(feature = "android", target_os = "android"))]
mod android_abi;
#[cfg(feature = "gpu")]
mod gpu;
#[cfg(feature = "wayland")]
mod wayland;
#[cfg(feature = "x11")]
mod x11;

pub use bridge::Bridge;
pub use clock::{
    eastern_offset_ms, eastern_time, system_now_ms, ClockAlarm, ClockScreen, ClockTimer,
    LocalTime,
};
pub use coordinator::{CoordinatorRow, CoordinatorScreen};
pub use cursor::{Cursor, CursorImage};
pub use geometry::{Affine2D, Point, Rect, Size};
pub use host::Host;
pub use image::{decode_base64, decode_rgba_base64, ImageData};
pub use input::{
    key_from_evdev, InputEvent, InputOutcome, InputState, Key, Modifiers, PointerButton,
    TouchPhase,
};
pub use pixel::{Color, FrameBuffer};
pub use protocol::{
    ActionKind, Message, Role, UiAction, UiItem, UiState, PROTOCOL_VERSION,
};
pub use renderer::RenderTarget;
pub use scene::{Node, NodeId, Paint, Scene};
pub use screen_mode::{
    action_switches_mode, ScreenMode, WindowProfile, ACTION_MODE_SWITCH,
    COORDINATOR_APP_ID, COORDINATOR_WINDOW_TITLE,
};
pub use text::{text_size, GLYPH_HEIGHT, GLYPH_WIDTH};
pub use text::has_glyph;
pub use text::{
    draw_text_styled, draw_text_wrapped, ellipsize, text_size_styled, wrap_text, wrap_text_size,
    FontFamily, TextAlign, TextStyle,
};
pub use wayland_buffer::{argb_word, clip_damage, ShmBuffer};

#[cfg(feature = "android")]
pub use android::{
    bytes_per_pixel, write_frame_to_slice, ANDROID_FORMAT_RGBA_8888,
    ANDROID_FORMAT_RGBX_8888, ANDROID_FORMAT_RGB_565,
};
#[cfg(all(feature = "android", target_os = "android"))]
pub use android::{AndroidHost, AndroidSurface};
#[cfg(feature = "gpu")]
pub use gpu::GpuRenderer;
#[cfg(feature = "wayland")]
pub use wayland::{
    page_surface_app_id, WaylandHost, WaylandWindow, PAGE_SURFACE_PREFIX,
};
#[cfg(feature = "x11")]
pub use x11::X11Window;
