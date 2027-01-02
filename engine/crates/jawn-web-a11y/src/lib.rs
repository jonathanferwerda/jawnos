//! The accessibility layer of `jawn-web`.
//!
//! The accessibility tree (`accessibility`: ARIA roles, names, states, focus
//! navigation and the Android snapshot) and the live AT-SPI D-Bus bridge
//! (`atspi_bridge`) walk the live DOM and depend on nothing else in the engine
//! except `jawn-web-dom`; they live in this small crate so an edit there
//! recompiles that layer instead of the whole `jawn-web` crate. `jawn-web`
//! re-exports the modules at its crate root, so every `crate::accessibility`
//! and `crate::atspi_bridge` path is unchanged.

pub mod accessibility;
pub mod atspi_bridge;
pub mod atspi_host;
