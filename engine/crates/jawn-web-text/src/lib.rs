//! Text layer of the `jawn-web` engine.
//!
//! The HTML tree builder (`html`), directional runs (`bidi`), the font stack
//! and rasterizer (`font`), the text engine that maps text to `jawn-ui` nodes
//! (`text`) and the base64/UTF-8 shims (`encoding`). `jawn-web` re-exports
//! these modules at its crate root, so every `crate::html`, `crate::text` path
//! is unchanged; splitting them out lets an edit here recompile this crate
//! instead of the whole engine.

pub mod bidi;
pub mod encoding;
pub mod font;
pub mod html;
pub mod text;
