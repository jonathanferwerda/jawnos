//! JawnOS's own web engine (A), first slice.
//!
//! `jawn-web` parses HTML and CSS, resolves a small cascade, lays out blocks
//! and inline text, and paints into the `jawn-ui` retained scene so the B
//! hosts (Wayland, Android, CPU/wgpu targets) can present it. Page `<script>`
//! elements run through the neutral `JsRuntime` seam; the default build
//! compiles in no JavaScript backend yet. Networking, images, forms and media
//! are later slices while the legacy engines stay the fallback.

mod css;
mod html;
mod layout;
mod runtime;
#[cfg(feature = "spidermonkey")]
mod spidermonkey;
mod style;

use jawn_ui::{FrameBuffer, Scene};

pub use css::{Declaration, Rule, Selector, StyleSheet};
pub use html::{Document, Element, Node};
pub use layout::{document_height, render_frame, render_scene};
pub use runtime::{HostFunction, JsError, JsObject, JsRuntime, JsValue, NullRuntime};
#[cfg(feature = "spidermonkey")]
pub use spidermonkey::SpiderMonkeyRuntime;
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

    /// The contents of executable `<script>` elements in document order.
    pub fn scripts(&self) -> Vec<String> {
        let mut scripts = Vec::new();
        collect_scripts(&self.document.children, &mut scripts);
        scripts
    }

    /// Evaluate the page's `<script>` elements in document order through the
    /// runtime seam, draining promise jobs after each script.
    pub fn run_scripts(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        for script in self.scripts() {
            runtime.eval(&script)?;
            runtime.drain_jobs()?;
        }
        Ok(())
    }
}

fn is_javascript_script(element: &Element) -> bool {
    let Some(kind) = element.attr("type") else {
        return true;
    };
    let mime = kind
        .split(';')
        .next()
        .unwrap_or("")
        .trim()
        .to_ascii_lowercase();
    mime.is_empty()
        || mime == "text/javascript"
        || mime == "application/javascript"
        || mime == "text/ecmascript"
        || mime == "application/ecmascript"
}

fn collect_scripts(nodes: &[Node], out: &mut Vec<String>) {
    for node in nodes {
        let Node::Element(element) = node else {
            continue;
        };
        if element.tag == "script" {
            if is_javascript_script(element) {
                let text = element.text_content();
                if !text.trim().is_empty() {
                    out.push(text);
                }
            }
        } else {
            collect_scripts(&element.children, out);
        }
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

    #[test]
    fn page_scripts_keep_document_order_and_skip_non_js() {
        let page = Page::parse(
            "<script>first()</script><div><script>second()</script></div>\
             <script type=\"application/json\">{}</script>\
             <script type=\"text/javascript; charset=utf-8\">third()</script>",
        );
        assert_eq!(page.scripts(), vec!["first()", "second()", "third()"]);
    }

    #[test]
    fn run_scripts_evaluates_in_order_and_drains_jobs() {
        use crate::runtime::test_support::RecordingRuntime;
        let page = Page::parse("<script>first()</script><script>second()</script>");
        let mut runtime = RecordingRuntime::new();
        page.run_scripts(&mut runtime).unwrap();
        assert_eq!(runtime.evals, vec!["first()", "second()"]);
        assert_eq!(runtime.drains, 2);
    }

    #[test]
    fn run_scripts_reports_a_missing_backend() {
        let page = Page::parse("<script>1 + 1</script>");
        let mut runtime = NullRuntime;
        let error = page.run_scripts(&mut runtime).unwrap_err();
        assert!(error.message.contains("unavailable"));
    }
}
