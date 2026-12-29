//! Network, storage and policy layer of the `jawn-web` engine.
//!
//! fetch and the HTTP cache (`net`, `cache`, `net/content_encoding` and
//! `http2`), origins and cookies (`storage`), the policy and trust model
//! (`policy`, `trust`, `csp`), the script transports (`xhr`, `websocket`),
//! IndexedDB-adjacent storage (`cache_storage`), WebAuthn (`webauthn`),
//! downloads and history (`download`, `history`), `url_api`, the worker
//! boundary (`spawn`), the service-worker guard (`service_worker`), `routes`
//! and the console/update helpers. `jawn-web` re-exports these modules at its
//! crate root, so every `crate::net`, `crate::storage` path is unchanged.

pub mod cache;
pub mod cache_storage;
pub mod console;
pub mod console_log;
pub mod csp;
pub mod download;
pub mod history;
pub mod http2;
pub mod net;
pub mod policy;
pub mod routes;
pub mod service_worker;
pub mod spawn;
pub mod storage;
pub mod trust;
pub mod update;
pub mod url_api;
pub mod webauthn;
pub mod websocket;
pub mod xhr;
