//! The browser-feature leaves of `jawn-web`.
//!
//! WebAudio, media elements, WebRTC, clipboard and IndexedDB each build their
//! own host functions and JS shims on the `jawn-web-core` runtime seam and
//! nothing else in the engine; they live in this small crate so an edit there
//! recompiles that leaf instead of the whole `jawn-web` crate. `jawn-web`
//! re-exports the modules at its crate root, so every `crate::audio`,
//! `crate::media`, `crate::rtc`, `crate::clipboard` and `crate::indexeddb`
//! path is unchanged.

pub mod audio;
pub mod clipboard;
pub mod indexeddb;
pub mod media;
pub mod rtc;

// The leaf modules reach the runtime seam and hardening guards through
// `crate::runtime` / `crate::hardening` / `crate::pins`; re-export the core
// modules here so those paths are unchanged after the split.
pub use jawn_web_core::{hardening, pins, runtime};
