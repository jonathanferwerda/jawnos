//! Block/inline layout and painting into the B retained scene.
//!
//! This first slice lays out normal-flow blocks (width from the containing
//! block, a declared `width` in pixels or percent, `min-width`/`max-width`
//! clamping, margins/padding/borders, optional `height`) and inline text runs
//! with simple whitespace collapsing and word wrapping. Backgrounds and
//! borders become scene fills and text becomes scene text nodes, so the same
//! damage/idle/host machinery in `jawn-ui` presents `jawn-web` output.

use jawn_ui::{text_size, Color, FrameBuffer, Node, Rect, Scene, TextAlign, GLYPH_HEIGHT};

use crate::css::StyleSheet;
use crate::html::{Document, Element, Node as HtmlNode};
use crate::style::{compute_style, ComputedStyle, Display, Length};

/// Layout one document into a retained scene of `width` × `height` pixels.
pub fn render_scene(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
) -> Scene {
    let width = width.max(1);
    let height = height.max(1);
    let mut nodes = Vec::new();
    // The default browser canvas is white.
    nodes.push(Node::fill(Rect::new(0, 0, width, height), Color::WHITE));
    let mut layout = Layout { sheet: stylesheet };
    let root_style = ComputedStyle::initial();
    layout.layout_children(
        &document.children,
        0,
        0,
        width,
        &[],
        &root_style,
        &mut nodes,
    );
    let mut scene = Scene::new();
    for node in nodes {
        scene.insert(node);
    }
    scene
}

/// Render a document into a CPU frame (the fallback target).
pub fn render_frame(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
) -> FrameBuffer {
    let width = width.max(1);
    let height = height.max(1);
    let scene = render_scene(document, stylesheet, width, height);
    let mut frame = FrameBuffer::new(width as u32, height as u32);
    scene.paint(&mut frame);
    frame
}

/// The laid-out document height for a given viewport width.
pub fn document_height(document: &Document, stylesheet: &StyleSheet, width: i32) -> i32 {
    let mut nodes = Vec::new();
    let mut layout = Layout { sheet: stylesheet };
    let root_style = ComputedStyle::initial();
    layout.layout_children(
        &document.children,
        0,
        0,
        width.max(1),
        &[],
        &root_style,
        &mut nodes,
    )
}

struct Layout<'a> {
    sheet: &'a StyleSheet,
}

/// Resolve a declared length against the containing block's content width.
fn resolve_length(length: Length, basis: i32) -> i32 {
    match length {
        Length::Px(px) => px.max(0),
        Length::Percent(pct) => (((basis as i64) * (pct as i64)) / 100).max(0) as i32,
    }
}

impl<'a> Layout<'a> {
    fn layout_children(
        &mut self,
        children: &[HtmlNode],
        x: i32,
        y: i32,
        width: i32,
        ancestors: &[&Element],
        parent_style: &ComputedStyle,
        out: &mut Vec<Node>,
    ) -> i32 {
        let mut cursor = 0i32;
        let mut inline: Vec<InlineItem> = Vec::new();
        for child in children {
            match child {
                HtmlNode::Text(text) => {
                    inline.push(InlineItem::Text(
                        text.clone(),
                        parent_style.color,
                        parent_style.font_scale,
                    ));
                }
                HtmlNode::Element(element) => {
                    let style = compute_style(element, ancestors, parent_style, self.sheet);
                    if style.display == Display::None {
                        continue;
                    }
                    if style.display == Display::Block {
                        if !inline.is_empty() {
                            let height = layout_inline(
                                &inline,
                                x,
                                y + cursor,
                                width,
                                parent_style.text_align,
                                out,
                            );
                            cursor += height;
                            inline.clear();
                        }
                        let mut next = ancestors.to_vec();
                        next.push(element);
                        cursor += self.layout_block(
                            element,
                            &style,
                            &next,
                            x,
                            y + cursor,
                            width,
                            out,
                        );
                    } else {
                        self.collect_inline(element, ancestors, &style, &mut inline);
                    }
                }
            }
        }
        if !inline.is_empty() {
            cursor += layout_inline(&inline, x, y + cursor, width, parent_style.text_align, out);
        }
        cursor
    }

    fn layout_block(
        &mut self,
        element: &Element,
        style: &ComputedStyle,
        ancestors: &[&Element],
        x: i32,
        y: i32,
        available_width: i32,
        out: &mut Vec<Node>,
    ) -> i32 {
        let margin = style.margin;
        let padding = style.padding;
        let border = style.border;
        let box_y = y + margin.top;
        let outer_width = (available_width - margin.left - margin.right).max(0);
        let mut content_width = match style.width {
            Some(width) => resolve_length(width, available_width),
            None => {
                (outer_width - border.left - border.right - padding.left - padding.right).max(0)
            }
        };
        if let Some(min_width) = style.min_width {
            content_width = content_width.max(resolve_length(min_width, available_width));
        }
        if let Some(max_width) = style.max_width {
            content_width = content_width.min(resolve_length(max_width, available_width));
        }
        let border_width =
            content_width + padding.left + padding.right + border.left + border.right;
        // Auto horizontal margins centre a block that declares a width.
        let margin_left = if style.width.is_some() && style.margin_left_auto {
            if style.margin_right_auto {
                ((available_width - border_width) / 2).max(0)
            } else {
                (available_width - border_width - margin.right).max(0)
            }
        } else {
            margin.left
        };
        let box_x = x + margin_left;
        let content_x = box_x + border.left + padding.left;
        let content_y = box_y + border.top + padding.top;
        let mut children = Vec::new();
        let content_height = self.layout_children(
            &element.children,
            content_x,
            content_y,
            content_width,
            ancestors,
            style,
            &mut children,
        );
        let content_height = content_height.max(style.height.unwrap_or(0));
        let box_height = border.top + padding.top + content_height + padding.bottom + border.bottom;
        if let Some(background) = style.background {
            if border_width > 0 && box_height > 0 {
                out.push(Node::fill(
                    Rect::new(box_x, box_y, border_width, box_height),
                    background,
                ));
            }
        }
        let border_color = style.border_color.unwrap_or(style.color);
        if border.top > 0 && border_width > 0 {
            out.push(Node::fill(
                Rect::new(box_x, box_y, border_width, border.top),
                border_color,
            ));
        }
        if border.bottom > 0 && border_width > 0 {
            out.push(Node::fill(
                Rect::new(box_x, box_y + box_height - border.bottom, border_width, border.bottom),
                border_color,
            ));
        }
        if border.left > 0 && box_height > 0 {
            out.push(Node::fill(
                Rect::new(box_x, box_y, border.left, box_height),
                border_color,
            ));
        }
        if border.right > 0 && box_height > 0 {
            out.push(Node::fill(
                Rect::new(
                    box_x + border_width - border.right,
                    box_y,
                    border.right,
                    box_height,
                ),
                border_color,
            ));
        }
        out.extend(children);
        margin.top + box_height + margin.bottom
    }

    fn collect_inline(
        &self,
        element: &Element,
        ancestors: &[&Element],
        style: &ComputedStyle,
        out: &mut Vec<InlineItem>,
    ) {
        if element.tag == "br" {
            out.push(InlineItem::Break);
            return;
        }
        let mut next = ancestors.to_vec();
        next.push(element);
        for child in &element.children {
            match child {
                HtmlNode::Text(text) => out.push(InlineItem::Text(
                    text.clone(),
                    style.color,
                    style.font_scale,
                )),
                HtmlNode::Element(child_element) => {
                    let child_style =
                        compute_style(child_element, &next, style, self.sheet);
                    if child_style.display == Display::None {
                        continue;
                    }
                    self.collect_inline(child_element, &next, &child_style, out);
                }
            }
        }
    }
}

enum InlineItem {
    Text(String, Color, i32),
    Break,
}

struct Piece {
    text: String,
    color: Color,
    scale: i32,
    width: i32,
}

struct LineState {
    pieces: Vec<Piece>,
    width: i32,
    max_scale: i32,
    pending_space: bool,
}

impl LineState {
    fn new() -> LineState {
        LineState {
            pieces: Vec::new(),
            width: 0,
            max_scale: 1,
            pending_space: false,
        }
    }

    fn push_word(&mut self, word: String, color: Color, scale: i32) {
        if self.pending_space && !self.pieces.is_empty() {
            let space_width = text_size(" ", scale).0;
            self.pieces.push(Piece {
                text: " ".into(),
                color,
                scale,
                width: space_width,
            });
            self.width += space_width;
        }
        self.pending_space = false;
        let width = text_size(&word, scale).0;
        self.pieces.push(Piece {
            text: word,
            color,
            scale,
            width,
        });
        self.width += width;
        self.max_scale = self.max_scale.max(scale);
    }

    fn finish(self, x: i32, y: i32, available: i32, align: TextAlign, out: &mut Vec<Node>) -> i32 {
        let line_height = self.max_scale * (GLYPH_HEIGHT + 1);
        let offset = match align {
            TextAlign::Left => 0,
            TextAlign::Center => (available - self.width) / 2,
            TextAlign::Right => available - self.width,
        }
        .max(0);
        let mut cursor = x + offset;
        for piece in self.pieces {
            if piece.text.trim().is_empty() {
                cursor += piece.width;
                continue;
            }
            let bounds = Rect::new(cursor, y, piece.width.max(1), piece.scale * GLYPH_HEIGHT);
            out.push(Node::text(bounds, &piece.text, piece.color, piece.scale));
            cursor += piece.width;
        }
        line_height
    }
}

fn layout_inline(
    items: &[InlineItem],
    x: i32,
    y: i32,
    width: i32,
    align: TextAlign,
    out: &mut Vec<Node>,
) -> i32 {
    let mut lines: Vec<LineState> = Vec::new();
    let mut current = LineState::new();
    for item in items {
        match item {
            InlineItem::Break => {
                lines.push(current);
                current = LineState::new();
            }
            InlineItem::Text(text, color, scale) => {
                feed_text(text, *color, *scale, width, &mut current, &mut lines);
            }
        }
    }
    if !current.pieces.is_empty() || lines.is_empty() {
        lines.push(current);
    }
    let mut cursor = 0i32;
    for line in lines {
        cursor += line.finish(x, y + cursor, width, align, out);
    }
    cursor
}

fn feed_text(
    text: &str,
    color: Color,
    scale: i32,
    width: i32,
    current: &mut LineState,
    lines: &mut Vec<LineState>,
) {
    let mut word = String::new();
    for ch in text.chars() {
        if ch.is_whitespace() {
            if !word.is_empty() {
                emit_word(&word, color, scale, width, current, lines);
                word.clear();
            }
            current.pending_space = true;
        } else {
            word.push(ch);
        }
    }
    if !word.is_empty() {
        emit_word(&word, color, scale, width, current, lines);
    }
}

fn emit_word(
    word: &str,
    color: Color,
    scale: i32,
    width: i32,
    current: &mut LineState,
    lines: &mut Vec<LineState>,
) {
    let word_width = text_size(word, scale).0;
    let space_width = if current.pending_space && !current.pieces.is_empty() {
        text_size(" ", scale).0
    } else {
        0
    };
    if !current.pieces.is_empty() && current.width + space_width + word_width > width {
        lines.push(std::mem::replace(current, LineState::new()));
    }
    current.push_word(word.to_string(), color, scale);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::css::StyleSheet;
    use crate::html::parse;

    fn scene_text_nodes(scene: &Scene) -> Vec<(Rect, String, Color, i32)> {
        let mut out = Vec::new();
        for (_, node) in scene.nodes() {
            if let jawn_ui::Paint::Text { text, scale } = &node.paint {
                out.push((node.bounds, text.clone(), node.color, *scale));
            }
        }
        out
    }

    #[test]
    fn block_background_padding_and_text_paint() {
        let document = parse("<div class=\"box\">Hi</div>");
        let sheet = StyleSheet::parse(
            ".box { background: #ff0000; padding: 4px; color: #ffffff; }",
        );
        let scene = render_scene(&document, &sheet, 40, 30);
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 25), Color::WHITE);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Hi");
        assert_eq!(texts[0].2, Color::WHITE);
        assert!(texts[0].0.x >= 4 && texts[0].0.y >= 4);
    }

    #[test]
    fn margins_inset_the_background() {
        let document = parse("<div class=\"box\">Hi</div>");
        let sheet = StyleSheet::parse(
            ".box { background: #00ff00; margin: 3px; padding: 2px; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(0, 0), Color::WHITE);
        assert_eq!(frame.pixel(3, 3), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn display_none_is_skipped() {
        let document = parse("<div class=\"box\">A</div><div class=\"gone\">B</div>");
        let sheet = StyleSheet::parse(
            ".box { background: #00ff00; padding: 4px; } .gone { display: none; background: #ff0000; }",
        );
        let scene = render_scene(&document, &sheet, 40, 40);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "A");
        let frame = render_frame(&document, &sheet, 40, 40);
        // The second block would paint red below the first; it must not.
        assert_eq!(frame.pixel(0, 20), Color::WHITE);
    }

    #[test]
    fn inline_text_wraps_within_the_block_width() {
        let document = parse("<p>one two three four five six</p>");
        let sheet = StyleSheet::parse("p { margin: 0; padding: 0; }");
        let scene = render_scene(&document, &sheet, 42, 80);
        let texts = scene_text_nodes(&scene);
        assert!(texts.len() >= 3, "expected wrapped words, got {texts:?}");
        let ys: Vec<i32> = texts.iter().map(|(rect, ..)| rect.y).collect();
        assert!(ys.iter().max().unwrap() > ys.iter().min().unwrap());
        for (rect, ..) in &texts {
            assert!(rect.right() <= 42, "word exceeds the content width: {rect:?}");
        }
        assert!(document_height(&document, &sheet, 42) > 8);
    }

    #[test]
    fn text_alignment_offsets_lines() {
        let document = parse("<p class=\"c\">A</p>");
        let sheet = StyleSheet::parse("p.c { text-align: center; } #r { text-align: right; }");
        let center = render_scene(&document, &sheet, 20, 20);
        let center_text = scene_text_nodes(&center);
        let width = jawn_ui::text_size("A", 1).0;
        assert_eq!(center_text[0].0.x, (20 - width) / 2);

        let document = parse("<p id=\"r\">A</p>");
        let right = render_scene(&document, &sheet, 20, 20);
        let right_text = scene_text_nodes(&right);
        assert_eq!(right_text[0].0.x, 20 - width);
    }

    #[test]
    fn cascade_and_inheritance_reach_painted_output() {
        let document = parse(
            "<style>.a { background: #ff0000; } #x { background: #00ff00; } body { color: #0000ff; }</style><body><div id=\"x\" class=\"a\"><span>A</span></div></body>",
        );
        let sheet = StyleSheet::parse(&document_text(&document));
        let scene = render_scene(&document, &sheet, 40, 40);
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 255, 0, 255));
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts[0].2, Color::rgba(0, 0, 255, 255), "body color inherits");
    }

    fn document_text(document: &Document) -> String {
        fn collect(nodes: &[HtmlNode], out: &mut String) {
            for node in nodes {
                if let HtmlNode::Element(element) = node {
                    if element.tag == "style" {
                        out.push_str(&element.text_content());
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

    #[test]
    fn height_declaration_sizes_an_empty_box() {
        let document = parse("<div class=\"h\"></div>");
        let sheet = StyleSheet::parse(".h { background: #ff0000; height: 20px; }");
        let frame = render_frame(&document, &sheet, 30, 30);
        assert_eq!(frame.pixel(5, 5), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(5, 25), Color::WHITE);
    }

    #[test]
    fn width_and_border_size_and_paint_the_box() {
        let document = parse("<div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".b { width: 10px; height: 8px; border: 2px solid #000000; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        // Border box: 10 content + 2*2 border = 14 wide, 8 + 2*2 = 12 tall.
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 0, 0, 255), "top border");
        assert_eq!(frame.pixel(13, 0), Color::rgba(0, 0, 0, 255), "right border end");
        assert_eq!(frame.pixel(14, 0), Color::WHITE, "explicit width stops the box");
        assert_eq!(frame.pixel(4, 4), Color::rgba(255, 0, 0, 255), "background inside");
        assert_eq!(frame.pixel(20, 20), Color::WHITE, "below the box");
    }

    #[test]
    fn border_without_color_paints_current_color() {
        let document = parse("<div class=\"b\">Hi</div>");
        let sheet = StyleSheet::parse(
            ".b { border: 3px solid; color: #00ff00; } body { color: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn percentage_width_resolves_against_the_containing_block() {
        let document = parse("<div class=\"outer\"><div class=\"inner\"></div></div>");
        let sheet = StyleSheet::parse(
            ".outer { width: 40px; padding: 2px; } .inner { width: 50%; height: 6px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        // Outer content is 40 wide, the inner block is 50% = 20, offset by padding 2.
        assert_eq!(frame.pixel(2, 2), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(21, 2), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(22, 2), Color::WHITE);
    }

    #[test]
    fn min_and_max_width_clamp_the_resolved_width() {
        let document = parse("<div class=\"a\"></div><div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".a { width: 10%; min-width: 20px; height: 5px; background: #ff0000; } \
             .b { width: 100%; max-width: 12px; height: 5px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        // a: min-width 20 beats 10% of 40 = 4.
        assert_eq!(frame.pixel(19, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 0), Color::WHITE);
        // b sits below a: max-width 12 beats 100% of 40.
        assert_eq!(frame.pixel(11, 5), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(12, 5), Color::WHITE);
    }

    #[test]
    fn auto_horizontal_margins_center_a_declared_width() {
        let document = parse("<div class=\"c\"></div><div class=\"f\"></div>");
        let sheet = StyleSheet::parse(
            ".c { width: 20px; height: 4px; margin: 0 auto; background: #ff0000; } \
             .f { margin: 0 auto; height: 4px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(9, 0), Color::WHITE);
        assert_eq!(frame.pixel(10, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(29, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(30, 0), Color::WHITE);
        // A block with no declared width still fills the line.
        assert_eq!(frame.pixel(0, 4), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(39, 4), Color::rgba(0, 255, 0, 255));
    }
}
