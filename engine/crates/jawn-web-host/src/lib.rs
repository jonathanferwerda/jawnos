//! The Page host spine of JawnOS's own web engine (A).
//!
//! `jawn-web` parses HTML and CSS, resolves a small cascade, lays out blocks
//! and inline text, and paints into the `jawn-ui` retained scene so the B
//! hosts (Wayland, Android, CPU/wgpu targets) can present it. The parsed page
//! is a live DOM (`dom.rs`) with mutation records, event dispatch
//! (`events.rs`), focus and forms basics (`forms.rs`), and a revision-keyed
//! `SceneCache`; page `<script>` elements run through the neutral `JsRuntime`
//! seam; the default build compiles in no JavaScript backend yet. A page owns
//! its origin-scoped storage (`storage.rs`: cookies, localStorage and
//! sessionStorage) with a durable profile file (`storage.rs` `Profile`), fetch
//! policy/transport with an HTTP cache (`net.rs`,
//! `cache.rs`), `XMLHttpRequest` with queued async streaming (`xhr.rs`) and the
//! WebSocket client (`websocket.rs`; the optional `native-tls` feature adds
//! HTTPS and `wss://`), an accessibility tree (`accessibility.rs`), a
//! download manager (`download.rs`), an origin-scoped IndexedDB core
//! (`indexeddb.rs`), Cache Storage (`cache_storage.rs`), a Canvas 2D core
//! rasterizer and JS shim (`canvas.rs`), a default-deny service-worker guard
//! (`service_worker.rs`), a WebAuthn credential core (`webauthn.rs`), an HTML
//! media element core (`media.rs`), a WebAudio graph core (`audio.rs`) and a
//! transport trust policy (`trust.rs`). Images,
//! media and full form-control layout are later
//! slices while the legacy engines stay the fallback.

pub mod backend;
mod content_process;
mod dom_bindings;
mod dynamic_assets;
#[cfg(feature = "jawnjs")]
pub mod jawnjs_backend;
mod ipc;
mod measure;
mod modules;
mod process;
mod sandbox;
mod scripts;
mod page_timers;
mod page_worker;
pub mod permissions;
pub mod route_bridge;
#[cfg(test)]
mod page_wiring_tests;
#[cfg(test)]
mod leaf_page_tests;

mod exports;
mod page;

pub use exports::*;
pub use page::{ASYNC_POLL_MS, DATE_COMPAT_JS, Page, PreparedFrame, ProfileBundleCounts, PumpProfile, SceneCache, render_html};
pub use page_worker::{PageWorker, PageWorkerConfig, PAGE_THREAD_STACK_BYTES};
