//! Dependency-free base of the `jawn-web` engine.
//!
//! These modules are the bottom of the `jawn-web` dependency graph and have no
//! dependency of their own beyond `std`: the neutral `JsRuntime` seam and its
//! `NullRuntime` fallback, host-call argument hardening and integrity script,
//! the SHA-256/base64/pin helpers, the script watchdog, in-process crash
//! containment and the promise-rejection log. `jawn-web` re-exports them under
//! its original module paths, so splitting them out changes no caller and lets
//! an edit to them recompile this small crate instead of the whole engine.

pub mod containment;
pub mod hardening;
pub mod pins;
pub mod rejections;
pub mod runtime;
pub mod watchdog;
