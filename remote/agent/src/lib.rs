//! JawnOS remote desktop agent: the wire contract from
//! `docs/remote-desktop-protocol.md`.
//!
//! `protocol`, `keys`, `inject`, `transport`, `stream` and `room` are pure:
//! they compile and test on any host. `capture` exposes a small cross-platform
//! interface (`CapturedFrame`, `CaptureConfig`, `raw_hash`) with the Windows
//! Graphics Capture pipeline behind `cfg(windows)`. `windows` is the only other
//! module that touches the OS, and it exists only in a `cfg(windows)` build.

pub mod capture;
pub mod chunk;
pub mod clipboard;
pub mod consent;
pub mod help;
pub mod inject;
pub mod keys;
pub mod local_input;
pub mod protocol;
pub mod room;
pub mod selftest;
pub mod session;
pub mod stream;
pub mod transport;
pub mod turn;
pub mod webrtc;

/// Two-way audio (Windows speaker and microphone).
pub mod audio;
/// Webcam capture (Windows Media Foundation).
pub mod camera;
/// Two-way audio and webcam session policy.
pub mod media;

#[cfg(windows)]
pub mod windows;

/// The customer-facing Windows UI (consent and the session indicator).
#[cfg(windows)]
pub mod ui;
