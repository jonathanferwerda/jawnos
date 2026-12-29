//! The JawnOS audio DSP layer.
//!
//! The block graph, insert/effect chain, mixer, plan and reverb sit in their
//! own crate above `jawn-audio-core` so an edit to one effect or the mixer
//! recompiles this small crate instead of the whole engine. `jawn-audio`
//! re-exports these modules at its crate root, so `crate::graph` / `crate::mixer`
//! paths in the remaining engine modules are unchanged.

pub mod effect;
pub mod graph;
pub mod mixer;
pub mod plan;
pub mod reverb;

// The graph reads the parameter table and the WAV helpers from the base crate
// through `crate::params` / `crate::wav`, exactly as before the split.
pub use jawn_audio_core::{params, wav};
