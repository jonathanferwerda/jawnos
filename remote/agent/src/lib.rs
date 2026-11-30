//! JawnOS remote desktop agent: the wire contract from
//! `docs/remote-desktop-protocol.md`.
//!
//! `protocol`, `keys`, `inject`, `transport` and `room` are pure: they compile
//! and test on any host. `windows` is the only module that touches SendInput,
//! and it exists only in a `cfg(windows)` build.

pub mod inject;
pub mod keys;
pub mod protocol;
pub mod room;
pub mod transport;

#[cfg(windows)]
pub mod windows;
