//! The JawnOS video engine: the frame graph and the opt-in feature layers.
//!
//! The dependency-free frame graph — [`Frame`], effects, context, geometry,
//! timeline, sources, sinks, camera, publishing, hardware encode and the
//! tool-backed codecs — lives in `jawn-video-core` so an edit there recompiles
//! that small crate instead of the whole engine. This crate re-exports it at
//! the crate root, so every `jawn_video::Frame` / `jawn_video::Source` path is
//! unchanged, and keeps the opt-in layers: `gst` (GStreamer), `remote`
//! (str0m remote desktop), `serve` (the JSON-line control surface and the
//! `jawn-video` binary) and `vision` (the TensorFlow Lite worker).

pub use jawn_video_core::*;

#[cfg(feature = "gst")]
mod gst;
#[cfg(feature = "remote")]
mod remote;
#[cfg(feature = "remote")]
mod remote_chunk;
#[cfg(feature = "remote")]
mod remote_session;
#[cfg(feature = "remote")]
mod remote_turn;
#[cfg(feature = "serve")]
pub mod serve;
/// The video service's media-router pipeline descriptor (j-kernel slice 6 engine port, job 00001369).
pub mod media_service;
#[cfg(feature = "vision")]
mod tflite;
mod vision;
mod vision_face;
mod vision_hands;
#[cfg(feature = "vision")]
mod vision_face_model;
#[cfg(feature = "vision")]
mod vision_hands_model;

#[cfg(feature = "gst")]
pub use gst::GstSource;
#[cfg(all(feature = "remote", feature = "serve"))]
pub use remote::{RemoteEvent, RemoteHost};
#[cfg(feature = "vision")]
pub use tflite::{TfliteInterpreter, TfliteModel, TfliteTensor};
pub use vision::{VisionConfig, VisionStatus, VisionWorker};
pub use vision_hands::{Gesture, HandResult, NormalizedRect, PalmDetection};

/// The engine build's version number: the repository `VERSION` at build time
/// (the same number the web host's update manifest is stamped with), falling
/// back to the crate version when no `VERSION` file was present.
pub const ENGINE_VERSION: &str = match option_env!("JAWNOS_ENGINE_VERSION") {
    Some(version) => version,
    None => env!("CARGO_PKG_VERSION"),
};
