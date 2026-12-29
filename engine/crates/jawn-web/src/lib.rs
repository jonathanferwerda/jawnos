//! JawnOS's own web engine (A) — the public facade.
//!
//! The Page host spine, the JS/host wiring and the content-process layer live
//! in `jawn-web-host`; the DOM/style/layout layer in `jawn-web-dom`, the
//! network/storage/policy layer in `jawn-web-net`, the text layer in
//! `jawn-web-text`, the browser-feature leaves in `jawn-web-leaf`, the
//! accessibility tree and AT-SPI bridge in `jawn-web-a11y` and the timers/WebGL
//! shims in `jawn-web-shims`. This crate re-exports the whole public API and
//! keeps the `jawn-web` host binaries, examples and integration tests.

pub use jawn_web_host::*;
