//! JawnOS's own web engine (A), first slice.
//!
//! `jawn-web` parses HTML and CSS, resolves a small cascade, lays out blocks
//! and inline text, and paints into the `jawn-ui` retained scene so the B
//! hosts (Wayland, Android, CPU/wgpu targets) can present it. This slice is
//! deliberately narrow: no script execution, networking, images, forms or
//! media yet. Each later slice adds a piece of the browser platform while the
//! legacy engines stay the fallback.

mod css;
mod html;
mod layout;
mod style;

use jawn_ui::{FrameBuffer, Scene};

pub use css::{Declaration, Rule, Selector, StyleSheet};
pub use html::{Document, Element, Node};
pub use layout::{document_height, render_frame, render_scene};
pub use style::{ComputedStyle, Display, Edges};

/// A parsed page: its DOM and the CSS collected from `<style>` elements.
#[derive(Clone, Debug, Default)]
pub struct Page {
    pub document: Document,
    pub stylesheet: StyleSheet,
}

impl Page {
    /// Parse an HTML document and its embedded `<style>` rules.
    pub fn parse(html_text: &str) -> Page {
        let document = html::parse(html_text);
        let css_text = collect_style_text(&document);
        let stylesheet = StyleSheet::parse(&css_text);
        Page {
            document,
            stylesheet,
        }
    }

    /// Lay the page out into a retained scene for the given viewport size.
    pub fn scene(&self, width: i32, height: i32) -> Scene {
        render_scene(&self.document, &self.stylesheet, width, height)
    }

    /// Render the page into a CPU frame buffer.
    pub fn frame(&self, width: i32, height: i32) -> FrameBuffer {
        render_frame(&self.document, &self.stylesheet, width, height)
    }

    /// The laid-out document height at a given viewport width.
    pub fn height(&self, width: i32) -> i32 {
        document_height(&self.document, &self.stylesheet, width)
    }
}

/// Parse and render one HTML string into a CPU frame.
pub fn render_html(html_text: &str, width: i32, height: i32) -> FrameBuffer {
    Page::parse(html_text).frame(width, height)
}

fn collect_style_text(document: &Document) -> String {
    fn collect(nodes: &[Node], out: &mut String) {
        for node in nodes {
            if let Node::Element(element) = node {
                if element.tag == "style" {
                    out.push_str(&element.text_content());
                    out.push('\n');
                } else {
                    collect(&element.children, out);
                }
            }
        }
    }
    let mut out = String::new();
    collect(&document.children, &mut out);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn page_parses_style_and_renders_a_frame() {
        let page = Page::parse(
            "<style>body { background: #102030; color: #ffffff; } .title { font-size: 14px; }</style>\
             <body><div class=\"title\">Hello</div></body>",
        );
        assert_eq!(page.stylesheet.rules.len(), 2);
        let frame = page.frame(120, 40);
        assert_eq!(frame.pixel(100, 0), jawn_ui::Color::rgba(0x10, 0x20, 0x30, 255));
        assert!(page.height(120) > 0);
    }

    #[test]
    fn render_html_handles_an_empty_document() {
        let frame = render_html("", 10, 10);
        assert_eq!(frame.pixel(5, 5), jawn_ui::Color::WHITE);
    }
}
