//! The JavaScript/host wiring layer of `jawn-web`.
//!
//! The permission prompt queue (`permissions`), the Manager route bridge
//! (`route_bridge`), backend selection and capability reporting (`backend`) and
//! the `jawnjs` runtime adapter (`jawnjs_backend`, feature-gated) live here so
//! an edit recompiles that layer instead of the whole `jawn-web` crate.
//! `jawn-web` re-exports the modules and items at its crate root, so every
//! `crate::permissions`, `crate::route_bridge` and `crate::backend` path is
//! unchanged.

pub mod backend;
#[cfg(feature = "jawnjs")]
pub mod jawnjs_backend;
pub mod permissions;
pub mod route_bridge;

// The moved modules name the runtime seam, storage/route policy and the timer
// clock through `crate::...`; re-export those sibling modules so the paths are
// unchanged after the split.
pub use jawn_web_core::{hardening, pins, runtime};
pub use jawn_web_net::policy::{self, PagePolicy, PageTrust};
pub use jawn_web_net::{routes, storage};
pub use jawn_web_shims::timers;

#[cfg(feature = "jawnjs")]
pub use jawnjs_backend::JawnJsRuntime;
