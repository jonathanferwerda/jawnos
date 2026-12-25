//! Layout-visible DOM API helpers for `jawn-web` (A4.3).
//!
//! `getBoundingClientRect()`, `clientWidth`/`clientHeight`, `window.innerWidth`/
//! `innerHeight` and `getComputedStyle()` report the boxes and styles `jawn-web`
//! actually laid out: the live DOM is snapshotted into the parser tree shape,
//! `layout::layout_element_boxes` records the border box placed for each
//! element, and `style::compute_style` resolves the house CSS subset (including
//! the viewport media filter and the house user stylesheet).

use std::sync::{Arc, Mutex};

use jawn_ui::{Color, TextAlign};

use crate::css::StyleSheet;
use crate::dom::{Dom, NodeId, DOCUMENT};
use crate::html::{Document, Element, Node as HtmlNode};
use crate::layout::{layout_element_boxes, ElementBox};
use crate::style::{
    compute_style, AlignItems, BorderStyle, BoxSizing, ComputedStyle, Display, FlexDirection,
    FlexWrap, JustifyContent, Length, Overflow, Position, TextTransform, WhiteSpace,
};

/// Shared style viewport + stylesheet snapshot the DOM bindings query.
#[derive(Clone)]
pub(crate) struct LayoutBindings {
    pub stylesheet: Arc<Mutex<StyleSheet>>,
    pub viewport: Arc<Mutex<(i32, i32)>>,
    /// View visibility (for `document.hidden`/`visibilityState`).
    pub visible: Option<Arc<std::sync::atomic::AtomicBool>>,
}

impl LayoutBindings {
    pub(crate) fn new(stylesheet: Arc<Mutex<StyleSheet>>, viewport: Arc<Mutex<(i32, i32)>>) -> LayoutBindings {
        LayoutBindings { stylesheet, viewport, visible: None }
    }

    pub(crate) fn with_visible(
        mut self,
        visible: Arc<std::sync::atomic::AtomicBool>,
    ) -> LayoutBindings {
        self.visible = Some(visible);
        self
    }
}

pub(crate) fn visible_json(layout: &LayoutBindings) -> String {
    let visible = layout
        .visible
        .as_ref()
        .map(|flag| flag.load(std::sync::atomic::Ordering::Relaxed))
        .unwrap_or(true);
    format!("{{\"visible\":{}}}", visible)
}

fn lock_style(layout: &LayoutBindings) -> StyleSheet {
    match layout.stylesheet.lock() {
        Ok(guard) => guard.clone(),
        Err(poison) => poison.into_inner().clone(),
    }
}

fn lock_viewport(layout: &LayoutBindings) -> (i32, i32) {
    let viewport = match layout.viewport.lock() {
        Ok(guard) => *guard,
        Err(poison) => *poison.into_inner(),
    };
    (viewport.0.max(1), viewport.1.max(1))
}

fn json_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if ch.is_control() => out.push(' '),
            ch => out.push(ch),
        }
    }
    out
}

fn color_hex(color: Color) -> String {
    format!("#{:02x}{:02x}{:02x}{:02x}", color.r, color.g, color.b, color.a)
}

fn display_name(display: Display) -> &'static str {
    match display {
        Display::Block => "block",
        Display::Inline => "inline",
        Display::InlineBlock => "inline-block",
        Display::None => "none",
        Display::Flex => "flex",
        Display::Grid => "grid",
    }
}

fn position_name(position: Position) -> &'static str {
    match position {
        Position::Static => "static",
        Position::Relative => "relative",
        Position::Absolute => "absolute",
        Position::Fixed => "fixed",
        Position::Sticky => "sticky",
    }
}

fn overflow_name(overflow: Overflow) -> &'static str {
    match overflow {
        Overflow::Visible => "visible",
        Overflow::Hidden => "hidden",
        Overflow::Clip => "clip",
        Overflow::Scroll => "scroll",
        Overflow::Auto => "auto",
    }
}

fn text_align_name(align: TextAlign) -> &'static str {
    match align {
        TextAlign::Left => "left",
        TextAlign::Center => "center",
        TextAlign::Right => "right",
        TextAlign::Justify => "justify",
    }
}

fn text_transform_name(transform: TextTransform) -> &'static str {
    match transform {
        TextTransform::None => "none",
        TextTransform::Uppercase => "uppercase",
        TextTransform::Lowercase => "lowercase",
        TextTransform::Capitalize => "capitalize",
    }
}

fn white_space_name(white_space: WhiteSpace) -> &'static str {
    match white_space {
        WhiteSpace::Normal => "normal",
        WhiteSpace::Nowrap => "nowrap",
        WhiteSpace::Pre => "pre",
        WhiteSpace::PreWrap => "pre-wrap",
        WhiteSpace::PreLine => "pre-line",
    }
}

fn border_style_name(style: BorderStyle) -> &'static str {
    match style {
        BorderStyle::Solid => "solid",
        BorderStyle::Dashed => "dashed",
        BorderStyle::Dotted => "dotted",
        BorderStyle::None => "none",
    }
}

fn box_sizing_name(sizing: BoxSizing) -> &'static str {
    match sizing {
        BoxSizing::ContentBox => "content-box",
        BoxSizing::BorderBox => "border-box",
    }
}

fn flex_direction_name(direction: FlexDirection) -> &'static str {
    match direction {
        FlexDirection::Row => "row",
        FlexDirection::RowReverse => "row-reverse",
        FlexDirection::Column => "column",
        FlexDirection::ColumnReverse => "column-reverse",
    }
}

fn flex_wrap_name(wrap: FlexWrap) -> &'static str {
    match wrap {
        FlexWrap::NoWrap => "nowrap",
        FlexWrap::Wrap => "wrap",
        FlexWrap::WrapReverse => "wrap-reverse",
    }
}

fn justify_name(justify: JustifyContent) -> &'static str {
    match justify {
        JustifyContent::FlexStart => "flex-start",
        JustifyContent::FlexEnd => "flex-end",
        JustifyContent::Center => "center",
        JustifyContent::SpaceBetween => "space-between",
        JustifyContent::SpaceAround => "space-around",
        JustifyContent::SpaceEvenly => "space-evenly",
    }
}

fn align_name(align: AlignItems) -> &'static str {
    match align {
        AlignItems::Stretch => "stretch",
        AlignItems::FlexStart => "flex-start",
        AlignItems::FlexEnd => "flex-end",
        AlignItems::Center => "center",
    }
}

fn length_text(length: Length) -> String {
    match length {
        Length::Px(px) => format!("{px}px"),
        Length::Percent(pct) => format!("{pct}%"),
        Length::Calc { px, percent } => {
            if percent == 0 {
                format!("{px}px")
            } else if px == 0 {
                format!("{percent}%")
            } else {
                format!(
                    "calc({percent}% {} {}px)",
                    if px < 0 { "-" } else { "+" },
                    px.abs()
                )
            }
        }
        Length::CalcEm { px, percent, em, rem } => {
            let px = px + em * 7 / 100 + rem * 7 / 100;
            format!(
                "calc({percent}% {} {}px)",
                if px < 0 { "-" } else { "+" },
                px.abs()
            )
        }
        Length::Em(value) => format!("{}em", value as f64 / 100.0),
        Length::Rem(value) => format!("{}rem", value as f64 / 100.0),
        Length::Min(a, b) => format!("min({}, {})", linear_text(a), linear_text(b)),
        Length::Max(a, b) => format!("max({}, {})", linear_text(a), linear_text(b)),
        Length::Clamp(a, b, c) => {
            format!("clamp({}, {}, {})", linear_text(a), linear_text(b), linear_text(c))
        }
    }
}

fn linear_text(linear: crate::style::LinearLength) -> String {
    if linear.em == 0 && linear.rem == 0 {
        if linear.percent == 0 {
            format!("{}px", linear.px)
        } else if linear.px == 0 {
            format!("{}%", linear.percent)
        } else {
            format!(
                "calc({}% {} {}px)",
                linear.percent,
                if linear.px < 0 { "-" } else { "+" },
                linear.px.abs()
            )
        }
    } else {
        let mut parts = Vec::new();
        if linear.px != 0 {
            parts.push(format!("{}px", linear.px));
        }
        if linear.percent != 0 {
            parts.push(format!("{}%", linear.percent));
        }
        if linear.em != 0 {
            parts.push(format!("{}em", linear.em as f64 / 100.0));
        }
        if linear.rem != 0 {
            parts.push(format!("{}rem", linear.rem as f64 / 100.0));
        }
        if parts.is_empty() {
            "0px".to_string()
        } else {
            format!("calc({})", parts.join(" + "))
        }
    }
}

/// The element-index path from the document root to `node`, matching the path
/// layout keys (`ElementBox::path`).
pub(crate) fn dom_node_path(dom: &Dom, node: NodeId) -> Option<Vec<usize>> {
    if node == DOCUMENT {
        return Some(Vec::new());
    }
    let mut path = Vec::new();
    let mut current = node;
    loop {
        let parent = dom.parent(current)?;
        let siblings = dom.element_children(parent);
        let index = siblings.iter().position(|child| *child == current)?;
        path.push(index);
        if parent == DOCUMENT {
            path.reverse();
            return Some(path);
        }
        current = parent;
    }
}

fn element_chain<'a>(document: &'a Document, path: &[usize]) -> Option<Vec<&'a Element>> {
    let mut chain = Vec::new();
    let mut nodes: &[HtmlNode] = &document.children;
    for &wanted in path {
        let mut seen = 0usize;
        let mut found: Option<&Element> = None;
        for node in nodes {
            if let HtmlNode::Element(element) = node {
                if seen == wanted {
                    found = Some(element);
                    break;
                }
                seen += 1;
            }
        }
        let element = found?;
        chain.push(element);
        nodes = &element.children;
    }
    Some(chain)
}

fn computed_style_for(
    dom: &Dom,
    layout: &LayoutBindings,
    node: NodeId,
) -> Option<ComputedStyle> {
    if node == DOCUMENT {
        return None;
    }
    let path = dom_node_path(dom, node)?;
    let document = dom.to_document();
    let chain = element_chain(&document, &path)?;
    let (width, height) = lock_viewport(layout);
    let sheet = lock_style(layout).for_viewport(width, height);
    let mut ancestors: Vec<&Element> = Vec::new();
    let mut style = ComputedStyle::initial();
    for element in chain {
        style = compute_style(element, &ancestors, &style, &sheet);
        ancestors.push(element);
    }
    Some(style)
}

/// `getComputedStyle(element)` as a JSON object of the house CSS subset.
pub(crate) fn computed_style_json(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> String {
    let Some(style) = computed_style_for(dom, layout, node) else {
        return "{}".to_string();
    };
    let mut decoration: Vec<&str> = Vec::new();
    if style.text_decoration.underline {
        decoration.push("underline");
    }
    if style.text_decoration.line_through {
        decoration.push("line-through");
    }
    if style.text_decoration.overline {
        decoration.push("overline");
    }
    let decoration = if decoration.is_empty() {
        "none".to_string()
    } else {
        decoration.join(" ")
    };
    let background = style
        .background
        .map(color_hex)
        .unwrap_or_else(|| "transparent".to_string());
    let border_color = style.border_color.unwrap_or(style.color);
    let width = style
        .width
        .map(length_text)
        .unwrap_or_else(|| "auto".to_string());
    let height = style
        .height
        .map(|value| format!("{value}px"))
        .unwrap_or_else(|| "auto".to_string());
    let overflow = if style.overflow_x == style.overflow_y {
        overflow_name(style.overflow_x).to_string()
    } else {
        format!(
            "{} {}",
            overflow_name(style.overflow_x),
            overflow_name(style.overflow_y)
        )
    };
    // Custom properties (`--name`) ride on the same object so
    // `getComputedStyle(el).getPropertyValue('--thejawn-white')` works as it
    // does in a browser (the Guide companion reads its rig colours there).
    let mut custom = String::new();
    for (name, value) in style.custom.iter() {
        custom.push_str(",\"");
        custom.push_str(&json_escape(name));
        custom.push_str("\":\"");
        custom.push_str(&json_escape(value));
        custom.push('"');
    }
    format!(
        "{{\"display\":\"{}\",\"position\":\"{}\",\"color\":\"{}\",\"backgroundColor\":\"{}\",\"fontSize\":\"{}px\",\"textAlign\":\"{}\",\"textDecoration\":\"{}\",\"textTransform\":\"{}\",\"whiteSpace\":\"{}\",\"marginTop\":\"{}px\",\"marginRight\":\"{}px\",\"marginBottom\":\"{}px\",\"marginLeft\":\"{}px\",\"paddingTop\":\"{}px\",\"paddingRight\":\"{}px\",\"paddingBottom\":\"{}px\",\"paddingLeft\":\"{}px\",\"borderTopWidth\":\"{}px\",\"borderRightWidth\":\"{}px\",\"borderBottomWidth\":\"{}px\",\"borderLeftWidth\":\"{}px\",\"borderColor\":\"{}\",\"borderStyle\":\"{}\",\"borderRadius\":\"{}px\",\"width\":\"{}\",\"height\":\"{}\",\"boxSizing\":\"{}\",\"overflow\":\"{}\",\"flexDirection\":\"{}\",\"flexWrap\":\"{}\",\"justifyContent\":\"{}\",\"alignItems\":\"{}\",\"rowGap\":\"{}px\",\"columnGap\":\"{}px\"{custom}}}",
        display_name(style.display),
        position_name(style.position),
        color_hex(style.color),
        background,
        style.font_scale * 7,
        text_align_name(style.text_align),
        json_escape(&decoration),
        text_transform_name(style.text_transform),
        white_space_name(style.white_space),
        style.margin.top,
        style.margin.right,
        style.margin.bottom,
        style.margin.left,
        style.padding.top,
        style.padding.right,
        style.padding.bottom,
        style.padding.left,
        style.border.top,
        style.border.right,
        style.border.bottom,
        style.border.left,
        color_hex(border_color),
        border_style_name(style.border_style),
        style.border_radius[0].max(0),
        width,
        height,
        box_sizing_name(style.box_sizing),
        overflow,
        flex_direction_name(style.flex_direction),
        flex_wrap_name(style.flex_wrap),
        justify_name(style.justify_content),
        align_name(style.align_items),
        style.row_gap,
        style.column_gap,
    )
}

fn element_box_for(
    dom: &Dom,
    layout: &LayoutBindings,
    node: NodeId,
) -> Option<ElementBox> {
    let (viewport_width, viewport_height) = lock_viewport(layout);
    let path = dom_node_path(dom, node)?;
    if path.is_empty() {
        return Some(ElementBox {
            path: Vec::new(),
            x: 0,
            y: 0,
            width: viewport_width,
            height: viewport_height,
            scroll_width: viewport_width,
            scroll_height: viewport_height,
        });
    }
    let document = dom.to_document();
    let sheet = lock_style(layout);
    let boxes = layout_element_boxes(&document, &sheet, viewport_width, viewport_height);
    boxes.into_iter().find(|element_box| element_box.path == path)
}

fn bounding_rect_parts(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> (i32, i32, i32, i32) {
    match element_box_for(dom, layout, node) {
        Some(element_box) => (
            element_box.x,
            element_box.y,
            element_box.width,
            element_box.height,
        ),
        None => (0, 0, 0, 0),
    }
}

/// `element.getBoundingClientRect()` as JSON (border box laid out by jawn-web).
pub(crate) fn bounding_rect_json(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> String {
    let (x, y, width, height) = bounding_rect_parts(dom, layout, node);
    format!(
        "{{\"x\":{},\"y\":{},\"width\":{},\"height\":{},\"top\":{},\"left\":{},\"right\":{},\"bottom\":{}}}",
        x,
        y,
        width,
        height,
        y,
        x,
        x + width,
        y + height
    )
}

/// `document.elementsFromPoint(x, y)` as a JSON array of node ids, innermost
/// first. Uses the same depth/recency hit test as pointer input
/// (`Dom::element_at_point`) and walks the hit element's ancestors.
pub(crate) fn elements_from_point_json(
    dom: &Dom,
    layout: &LayoutBindings,
    x: i32,
    y: i32,
) -> String {
    let (viewport_width, viewport_height) = lock_viewport(layout);
    let document = dom.to_document();
    let sheet = lock_style(layout);
    let boxes = layout_element_boxes(&document, &sheet, viewport_width, viewport_height);
    let mut ids: Vec<NodeId> = Vec::new();
    let mut current = dom.element_at_point(&boxes, x, y);
    while let Some(node) = current {
        if dom.is_element(node) {
            ids.push(node);
        }
        current = dom.parent(node);
    }
    let mut out = String::from("[");
    for (index, id) in ids.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&id.to_string());
    }
    out.push(']');
    out
}

/// `element.clientWidth`/`clientHeight` as JSON (padding box: border box
/// minus borders, the layout jawn-web actually placed).
pub(crate) fn client_metrics_json(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> String {
    let (_, _, width, height) = bounding_rect_parts(dom, layout, node);
    let border = computed_style_for(dom, layout, node)
        .map(|style| style.border)
        .unwrap_or_default();
    let client_width = (width - border.left - border.right).max(0);
    let client_height = (height - border.top - border.bottom).max(0);
    format!("{{\"width\":{},\"height\":{}}}", client_width, client_height)
}

/// `window.innerWidth`/`innerHeight` as JSON.
pub(crate) fn viewport_json(layout: &LayoutBindings) -> String {
    let (width, height) = lock_viewport(layout);
    format!("{{\"width\":{},\"height\":{}}}", width, height)
}

/// `element.scrollWidth`/`scrollHeight` as JSON (scrollable content extent).
pub(crate) fn scroll_metrics_json(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> String {
    let (width, height) = match element_box_for(dom, layout, node) {
        Some(element_box) => (element_box.scroll_width, element_box.scroll_height),
        None => (0, 0),
    };
    format!("{{\"width\":{},\"height\":{}}}", width, height)
}

/// Clamp a requested scroll offset to the element's scrollable extent.
pub(crate) fn clamped_scroll(
    dom: &Dom,
    layout: &LayoutBindings,
    node: NodeId,
    left: i32,
    top: i32,
) -> (i32, i32) {
    let Some(element_box) = element_box_for(dom, layout, node) else {
        return (left.max(0), top.max(0));
    };
    let border = computed_style_for(dom, layout, node)
        .map(|style| style.border)
        .unwrap_or_default();
    let client_width = (element_box.width - border.left - border.right).max(0);
    let client_height = (element_box.height - border.top - border.bottom).max(0);
    let max_left = (element_box.scroll_width - client_width).max(0);
    let max_top = (element_box.scroll_height - client_height).max(0);
    (left.clamp(0, max_left), top.clamp(0, max_top))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bindings(sheet: &str, width: i32, height: i32) -> LayoutBindings {
        LayoutBindings::new(
            Arc::new(Mutex::new(StyleSheet::parse(sheet))),
            Arc::new(Mutex::new((width, height))),
        )
    }

    #[test]
    fn scroll_metrics_and_clamping_follow_layout() {
        let dom = Dom::parse("<div id=\"sc\"><div id=\"big\"></div></div>");
        let sc = dom.get_element_by_id("sc").unwrap();
        let layout = bindings(
            "#sc { width: 10px; height: 8px; overflow: hidden; } \
             #big { width: 30px; height: 20px; }",
            40,
            40,
        );
        assert_eq!(
            scroll_metrics_json(&dom, &layout, sc),
            "{\"width\":30,\"height\":20}"
        );
        assert_eq!(clamped_scroll(&dom, &layout, sc, 999, 999), (20, 12));
        assert_eq!(clamped_scroll(&dom, &layout, sc, -5, 4), (0, 4));
        assert_eq!(
            client_metrics_json(&dom, &layout, sc),
            "{\"width\":10,\"height\":8}"
        );

        let visible = bindings(
            "#sc { width: 10px; height: 8px; overflow: visible; } \
             #big { width: 30px; height: 20px; }",
            40,
            40,
        );
        assert_eq!(
            scroll_metrics_json(&dom, &visible, sc),
            "{\"width\":10,\"height\":8}",
            "a non-scroll container reports its fixed box, not the 30x20 child"
        );
    }

    #[test]
    fn bounding_rect_follows_scroll_offset_and_overflow_names_clip() {
        let mut dom = Dom::parse("<div id=\"sc\"><div id=\"big\"></div></div>");
        let sc = dom.get_element_by_id("sc").unwrap();
        let big = dom.get_element_by_id("big").unwrap();
        let layout = bindings(
            "#sc { width: 10px; height: 8px; overflow: hidden; } \
             #big { width: 30px; height: 8px; }",
            40,
            40,
        );
        assert_eq!(bounding_rect_parts(&dom, &layout, big), (0, 0, 30, 8));
        dom.set_scroll_offset(sc, 5, 0);
        assert_eq!(bounding_rect_parts(&dom, &layout, big), (-5, 0, 30, 8));

        let clip_dom = Dom::parse("<div id=\"c\"></div>");
        let c = clip_dom.get_element_by_id("c").unwrap();
        let clip_layout = bindings("#c { overflow: clip hidden; }", 40, 40);
        let computed = computed_style_json(&clip_dom, &clip_layout, c);
        assert!(
            computed.contains("\"overflow\":\"clip hidden\""),
            "{computed}"
        );
    }

    #[test]
    fn computed_style_reports_calc_widths() {
        let dom = Dom::parse("<div id=\"w\"></div>");
        let w = dom.get_element_by_id("w").unwrap();
        let layout = bindings("#w { width: calc(100% - 20px); }", 100, 40);
        let computed = computed_style_json(&dom, &layout, w);
        assert!(
            computed.contains("\"width\":\"calc(100% - 20px)\""),
            "{computed}"
        );
        let plain = bindings("#w { width: calc(10px * 2); }", 100, 40);
        let computed = computed_style_json(&dom, &plain, w);
        assert!(computed.contains("\"width\":\"20px\""), "{computed}");
    }
}
