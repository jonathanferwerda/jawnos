//! The dependency-free base of the JawnOS audio engine.
//!
//! These modules were split out of the `jawn-audio` crate so an edit to the
//! protocol, auth, session, WAV format or backend table recompiles only this
//! small crate instead of the whole engine. `jawn-audio` re-exports every
//! module at its crate root, so `crate::proto` and `crate::wav` paths in the
//! remaining engine modules are unchanged.

pub mod auth;
pub mod backends;
pub mod bearing;
pub mod control;
pub mod device;
pub mod disk;
pub mod monbus;
pub mod params;
pub mod pipewire_guard;
pub mod proto;
pub mod render;
pub mod roundtrip;
pub mod session;
pub mod speaker_math;
pub mod wav;
pub mod wav_read;
/// The audio service's media-router pipeline descriptor (j-kernel slice 6 engine port, job 00001369).
pub mod media_service;
