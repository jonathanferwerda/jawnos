//! JawnOS remote desktop agent: the wire contract from
//! `docs/remote-desktop-protocol.md`.
//!
//! `protocol`, `keys` and `inject` are pure: they compile and test on any host.
//! `windows` is the only module that touches SendInput, and it exists only in a
//! `cfg(windows)` build.

pub mod inject;
pub mod keys;
pub mod protocol;

#[cfg(windows)]
pub mod windows;
