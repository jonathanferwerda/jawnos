//! DOM, style, layout and paint layer of the `jawn-web` engine.
//!
//! The live DOM with mutation records and observer hooks (`dom`), event
//! dispatch (`events`) and document selection (`selection`), CSS selectors and
//! the cascade (`css`), computed style (`style`), the layout engine and scene
//! painting (`layout`, `layout_api`), CSS animations (`anim`), the Canvas 2D
//! rasterizer (`canvas`), form controls (`forms`) and image decoding
//! (`image_decode`). These ten modules reference each other in a tight
//! strongly-connected component, so they live in one crate; `jawn-web`
//! re-exports them at its crate root, so every `crate::dom`, `crate::style`
//! path there is unchanged.

pub mod anim;
pub mod canvas;
pub mod css;
pub mod dom;
pub mod events;
pub mod forms;
pub mod image_decode;
pub mod layout;
pub mod layout_api;
pub mod selection;
pub mod style;
