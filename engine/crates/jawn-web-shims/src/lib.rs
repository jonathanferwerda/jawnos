//! The page shim leaves of `jawn-web`.
//!
//! The timer and animation-frame queue with the house `Date` clock (`timers`)
//! and the WebGL core shim over the canvas layer (`webgl`) depend only on
//! `jawn-web-core` and `jawn-web-dom`; they live in this small crate so an edit
//! there recompiles that leaf instead of the whole `jawn-web` crate. `jawn-web`
//! re-exports the modules at its crate root, so every `crate::timers` and
//! `crate::webgl` path is unchanged.

pub mod timers;
pub mod webgl;

// The shim modules reach the core runtime and hardening helpers and the DOM
// canvas/image-decode layer through `crate::...`; re-export them here so those
// paths are unchanged after the split.
pub use jawn_web_core::{hardening, pins, runtime};
pub use jawn_web_dom::{canvas, image_decode};
