//! Layout-visible DOM API helpers for `jawn-web` (A4.3).
//!
//! `getBoundingClientRect()`, `clientWidth`/`clientHeight`, `window.innerWidth`/
//! `innerHeight` and `getComputedStyle()` report the boxes and styles `jawn-web`
//! actually laid out: the live DOM is snapshotted into the parser tree shape,
//! `layout::layout_element_boxes` records the border box placed for each
//! element, and `style::compute_style` resolves the house CSS subset (including
//! the viewport media filter and the house user stylesheet).

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use jawn_ui::{Color, Cursor, TextAlign};

use crate::css::StyleSheet;
use crate::dom::{Dom, NodeId, DOCUMENT};
use jawn_web_text::html::{Document, Element, Node as HtmlNode};
use crate::layout::{
    layout_element_boxes_with_filtered_animations_and_style_cache, resolve_offset_length,
    ElementBox,
};
use crate::style::{
    compute_style, AlignItems, BorderStyle, BoxSizing, ComputedStyle, Display, FlexDirection,
    FlexWrap, JustifyContent, Length, Overflow, Position, TextTransform, Visibility, WhiteSpace,
};

/// Shared style viewport + stylesheet snapshot the DOM bindings query.
#[derive(Clone)]
pub struct LayoutBindings {
    pub stylesheet: Arc<Mutex<StyleSheet>>,
    pub viewport: Arc<Mutex<(i32, i32)>>,
    /// View visibility (for `document.hidden`/`visibilityState`).
    pub visible: Option<Arc<std::sync::atomic::AtomicBool>>,
    /// Stylesheet generation shared with the Page (bumped by `refresh_styles`).
    pub style_version: Arc<AtomicU64>,
    /// Cached element boxes for the last layout, keyed by DOM revision, viewport
    /// and stylesheet generation (A4.7, job 00000411). The Guide companion and
    /// jQuery call `getBoundingClientRect()` many times per frame; laying the
    /// whole page out on every call was the live companion's largest CPU cost.
    boxes: Arc<Mutex<Option<LayoutBoxCache>>>,
    /// How many full layout passes the cache has run (diagnostics/tests).
    layout_runs: Arc<AtomicU64>,
    /// The Page's CSS animation timeline, so DOM box queries see a running
    /// transform animation's overrides.
    animations: Option<Arc<Mutex<crate::anim::CssAnimations>>>,
    /// The Page's decoded image cache, so `HTMLImageElement` reports its
    /// natural size and `complete` for a fetched `<img src>`.
    images: Option<crate::image_decode::ImageCache>,
    /// The stylesheet filtered for the current viewport, cached until the sheet
    /// generation or the viewport changes. `getComputedStyle()` runs on every
    /// clock tick; filtering and re-indexing the whole sheet per call was a
    /// large CPU cost on the live Manager page.
    viewport_sheet: Arc<Mutex<Option<ViewportSheetCache>>>,
    /// Shared computed-style cache (keyed by `element.dom_node`) from the Page.
    style_cache: Option<Arc<Mutex<crate::layout::StyleCache>>>,
    /// Base-style generation (stylesheet parse / reduced motion only), so an
    /// animation-override frame does not clear the style cache.
    base_style_generation: Option<Arc<AtomicU64>>,
}

struct ViewportSheetCache {
    style_version: u64,
    width: i32,
    height: i32,
    sheet: Arc<StyleSheet>,
}

struct LayoutBoxCache {
    revision: u64,
    width: i32,
    height: i32,
    style_version: u64,
    boxes: Arc<Vec<ElementBox>>,
}

impl LayoutBindings {
    pub fn new(
        stylesheet: Arc<Mutex<StyleSheet>>,
        viewport: Arc<Mutex<(i32, i32)>>,
        style_version: Arc<AtomicU64>,
    ) -> LayoutBindings {
        LayoutBindings {
            stylesheet,
            viewport,
            visible: None,
            style_version,
            boxes: Arc::new(Mutex::new(None)),
            layout_runs: Arc::new(AtomicU64::new(0)),
            animations: None,
            images: None,
            viewport_sheet: Arc::new(Mutex::new(None)),
            style_cache: None,
            base_style_generation: None,
        }
    }

    pub fn with_visible(
        mut self,
        visible: Arc<std::sync::atomic::AtomicBool>,
    ) -> LayoutBindings {
        self.visible = Some(visible);
        self
    }

    pub fn with_animations(
        mut self,
        animations: Arc<Mutex<crate::anim::CssAnimations>>,
    ) -> LayoutBindings {
        self.animations = Some(animations);
        self
    }

    pub fn with_images(
        mut self,
        images: crate::image_decode::ImageCache,
    ) -> LayoutBindings {
        self.images = Some(images);
        self
    }

    pub fn with_style_cache(
        mut self,
        cache: Arc<Mutex<crate::layout::StyleCache>>,
    ) -> LayoutBindings {
        self.style_cache = Some(cache);
        self
    }

    pub fn with_base_style_generation(
        mut self,
        generation: Arc<AtomicU64>,
    ) -> LayoutBindings {
        self.base_style_generation = Some(generation);
        self
    }

    /// Full layout passes run so far (test/diagnostic hook for the box cache).
    pub fn layout_runs(&self) -> u64 {
        self.layout_runs.load(Ordering::Relaxed)
    }
}

/// The element boxes for the current DOM revision, viewport and stylesheet
/// generation, reusing the cached layout when none of them changed.
fn layout_boxes(dom: &Dom, layout: &LayoutBindings) -> Arc<Vec<ElementBox>> {
    let (viewport_width, viewport_height) = lock_viewport(layout);
    let revision = dom.revision();
    let style_version = layout.style_version.load(Ordering::Relaxed);
    if let Ok(guard) = layout.boxes.lock() {
        if let Some(cache) = guard.as_ref() {
            if cache.revision == revision
                && cache.width == viewport_width
                && cache.height == viewport_height
                && cache.style_version == style_version
            {
                return cache.boxes.clone();
            }
        }
    }
    let document = dom.to_document();
    let sheet = viewport_style(layout);
    if let Some(cache) = layout.style_cache.as_ref() {
        let key = (
            dom.style_revision(),
            layout
                .base_style_generation
                .as_ref()
                .map(|generation| generation.load(Ordering::Relaxed))
                .unwrap_or_else(|| layout.style_version.load(Ordering::Relaxed)),
            viewport_width,
            viewport_height,
        );
        if let Ok(mut guard) = cache.lock() {
            guard.prepare(key);
        }
    }
    let overrides = layout
        .animations
        .as_ref()
        .and_then(|animations| animations.lock().ok().map(|state| state.overrides().clone()));
    let boxes = Arc::new(layout_element_boxes_with_filtered_animations_and_style_cache(
        &document,
        sheet.as_ref(),
        viewport_width,
        viewport_height,
        overrides.as_ref(),
        layout.style_cache.as_deref(),
    ));
    layout.layout_runs.fetch_add(1, Ordering::Relaxed);
    if let Ok(mut guard) = layout.boxes.lock() {
        *guard = Some(LayoutBoxCache {
            revision,
            width: viewport_width,
            height: viewport_height,
            style_version,
            boxes: boxes.clone(),
        });
    }
    boxes
}

/// `window.matchMedia(query)` result against the current viewport and media
/// preferences (`prefers-reduced-motion`, desktop hover/pointer defaults).
pub fn match_media_json(layout: &LayoutBindings, query: &str) -> String {
    let (width, height) = lock_viewport(layout);
    let reduced = with_style(layout, |sheet| sheet.reduced_motion);
    let matches = crate::css::match_media_list(query, width, height, reduced, true, true, true)
        .unwrap_or(false);
    format!("{{\"matches\":{}}}", matches)
}

pub fn visible_json(layout: &LayoutBindings) -> String {
    let visible = layout
        .visible
        .as_ref()
        .map(|flag| flag.load(std::sync::atomic::Ordering::Relaxed))
        .unwrap_or(true);
    format!("{{\"visible\":{}}}", visible)
}

/// Run `f` against the shared stylesheet while it is locked, without cloning
/// the whole sheet (A4.7: the live Manager's `getComputedStyle` calls cloned
/// and re-indexed the stylesheet several times a second).
fn with_style<R>(layout: &LayoutBindings, f: impl FnOnce(&StyleSheet) -> R) -> R {
    match layout.stylesheet.lock() {
        Ok(guard) => f(&guard),
        Err(poison) => f(&poison.into_inner()),
    }
}

/// The stylesheet filtered for the current viewport, cached until the stylesheet
/// generation or the viewport changes.
fn viewport_style(layout: &LayoutBindings) -> Arc<StyleSheet> {
    let (width, height) = lock_viewport(layout);
    let style_version = layout.style_version.load(Ordering::Relaxed);
    if let Ok(guard) = layout.viewport_sheet.lock() {
        if let Some(cache) = guard.as_ref() {
            if cache.style_version == style_version
                && cache.width == width
                && cache.height == height
            {
                return cache.sheet.clone();
            }
        }
    }
    let filtered = Arc::new(with_style(layout, |sheet| sheet.for_viewport(width, height)));
    if let Ok(mut guard) = layout.viewport_sheet.lock() {
        *guard = Some(ViewportSheetCache {
            style_version,
            width,
            height,
            sheet: filtered.clone(),
        });
    }
    filtered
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

fn visibility_name(visibility: Visibility) -> &'static str {
    match visibility {
        Visibility::Visible => "visible",
        Visibility::Hidden => "hidden",
    }
}

/// `opacity` as `getComputedStyle` reports it (`1`, `0.5`, `0`).
fn opacity_text(opacity: i32) -> String {
    let value = opacity.clamp(0, 100) as f64 / 100.0;
    format!("{value}")
}

fn display_name(display: Display) -> &'static str {
    match display {
        Display::Block => "block",
        Display::Inline => "inline",
        Display::InlineBlock => "inline-block",
        Display::None => "none",
        Display::Flex => "flex",
        Display::Grid => "grid",
        Display::Contents => "contents",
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
pub fn dom_node_path(dom: &Dom, node: NodeId) -> Option<Vec<usize>> {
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
    let (width, height) = lock_viewport(layout);
    let cache = layout.style_cache.as_ref();
    if let Some(cache) = cache {
        let generation = layout
            .base_style_generation
            .as_ref()
            .map(|generation| generation.load(Ordering::Relaxed))
            .unwrap_or_else(|| layout.style_version.load(Ordering::Relaxed));
        if let Ok(mut guard) = cache.lock() {
            guard.prepare((dom.style_revision(), generation, width, height));
            if let Some(style) = guard.styles.get(&(node as u64)).cloned() {
                guard.hits += 1;
                return Some(style);
            }
        }
    }
    let path = dom_node_path(dom, node)?;
    let document = dom.to_document();
    let chain = element_chain(&document, &path)?;
    let sheet = viewport_style(layout);
    let mut ancestors: Vec<&Element> = Vec::new();
    let mut style = ComputedStyle::initial();
    for element in chain {
        style = compute_style(element, &ancestors, &style, sheet.as_ref());
        ancestors.push(element);
    }
    if let Some(cache) = cache {
        if let Ok(mut guard) = cache.lock() {
            guard.misses += 1;
            guard.styles.insert(node as u64, style.clone());
        }
    }
    Some(style)
}

/// Containing-block border box `(x, y, width, height)` for resolving a
/// positioned element's percentage offsets and used `auto` offsets:
/// the viewport for fixed, the nearest positioned ancestor for absolute,
/// and the parent box otherwise (job 00000491).
fn containing_block_box(
    dom: &Dom,
    layout: &LayoutBindings,
    node: NodeId,
    style: &ComputedStyle,
) -> (i32, i32, i32, i32) {
    let (vw, vh) = lock_viewport(layout);
    let viewport = (0, 0, vw, vh);
    match style.position {
        Position::Fixed => viewport,
        Position::Absolute => {
            let mut current = dom.parent(node);
            while let Some(parent) = current {
                if parent == DOCUMENT {
                    break;
                }
                let positioned = computed_style_for(dom, layout, parent)
                    .map_or(false, |parent_style| parent_style.position != Position::Static);
                if positioned {
                    if let Some(b) = element_box_for(dom, layout, parent) {
                        return (b.x, b.y, b.width, b.height);
                    }
                }
                current = dom.parent(parent);
            }
            viewport
        }
        _ => match dom
            .parent(node)
            .and_then(|parent| element_box_for(dom, layout, parent))
        {
            Some(b) => (b.x, b.y, b.width, b.height),
            None => viewport,
        },
    }
}

/// The computed CSS `cursor` of the topmost pointer-events box at viewport
/// point `(x, y)`, resolved from the laid-out document snapshot and stylesheet.
pub fn cursor_at_point(
    document: &Document,
    sheet: &StyleSheet,
    boxes: &[ElementBox],
    x: i32,
    y: i32,
) -> Option<Cursor> {
    let mut best: Option<(usize, &[usize])> = None;
    for b in boxes {
        if !b.pointer_events || b.width <= 0 || b.height <= 0 {
            continue;
        }
        if x < b.x || y < b.y || x >= b.x + b.width || y >= b.y + b.height {
            continue;
        }
        if best.map_or(true, |(depth, _)| b.path.len() >= depth) {
            best = Some((b.path.len(), b.path.as_slice()));
        }
    }
    let (_, path) = best?;
    let chain = element_chain(document, path)?;
    let mut ancestors: Vec<&Element> = Vec::new();
    let mut style = ComputedStyle::initial();
    for element in chain {
        style = compute_style(element, &ancestors, &style, sheet);
        ancestors.push(element);
    }
    Some(style.cursor)
}

/// `getComputedStyle(element)` as a JSON object of the house CSS subset.
pub fn computed_style_json(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> String {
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
    let height = if let Some(value) = style.height {
        format!("{value}px")
    } else if let Some(length) = style.height_calc {
        length_text(length)
    } else if let Some(pct) = style.height_percent {
        format!("{pct}%")
    } else {
        "auto".to_string()
    };
    // Positioned elements report used offsets in px (job 00000491):
    // percentage/calc offsets resolve against the containing block and
    // `auto` sides take the laid-out box's used offset, matching browsers
    // (Manager window restore parseFloats these). Static elements keep
    // the declared text (browsers report `auto` there regardless).
    let (top, right, bottom, left) = if style.position == Position::Static {
        (
            style.top.map(length_text).unwrap_or_else(|| "auto".to_string()),
            style.right.map(length_text).unwrap_or_else(|| "auto".to_string()),
            style.bottom.map(length_text).unwrap_or_else(|| "auto".to_string()),
            style.left.map(length_text).unwrap_or_else(|| "auto".to_string()),
        )
    } else {
        let (cbx, cby, cbw, cbh) = containing_block_box(dom, layout, node, &style);
        let elbox = element_box_for(dom, layout, node);
        let used_offset = |declared: Option<Length>, basis: i32, auto_used: Option<i32>| -> String {
            match declared {
                Some(length) => format!("{}px", resolve_offset_length(length, basis)),
                None => match auto_used {
                    Some(v) => format!("{v}px"),
                    None => "auto".to_string(),
                },
            }
        };
        (
            used_offset(style.top, cbh, elbox.as_ref().map(|b| b.y - cby)),
            used_offset(style.right, cbw, elbox.as_ref().map(|b| cbx + cbw - (b.x + b.width))),
            used_offset(style.bottom, cbh, elbox.as_ref().map(|b| cby + cbh - (b.y + b.height))),
            used_offset(style.left, cbw, elbox.as_ref().map(|b| b.x - cbx)),
        )
    };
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
        "{{\"display\":\"{}\",\"position\":\"{}\",\"visibility\":\"{}\",\"opacity\":\"{}\",\"color\":\"{}\",\"backgroundColor\":\"{}\",\"fontSize\":\"{}px\",\"textAlign\":\"{}\",\"textDecoration\":\"{}\",\"textTransform\":\"{}\",\"whiteSpace\":\"{}\",\"marginTop\":\"{}px\",\"marginRight\":\"{}px\",\"marginBottom\":\"{}px\",\"marginLeft\":\"{}px\",\"paddingTop\":\"{}px\",\"paddingRight\":\"{}px\",\"paddingBottom\":\"{}px\",\"paddingLeft\":\"{}px\",\"borderTopWidth\":\"{}px\",\"borderRightWidth\":\"{}px\",\"borderBottomWidth\":\"{}px\",\"borderLeftWidth\":\"{}px\",\"borderColor\":\"{}\",\"borderStyle\":\"{}\",\"borderRadius\":\"{}px\",\"width\":\"{}\",\"height\":\"{}\",\"boxSizing\":\"{}\",\"overflow\":\"{}\",\"top\":\"{}\",\"right\":\"{}\",\"bottom\":\"{}\",\"left\":\"{}\",\"zIndex\":\"{}\",\"flexDirection\":\"{}\",\"flexWrap\":\"{}\",\"justifyContent\":\"{}\",\"alignItems\":\"{}\",\"rowGap\":\"{}px\",\"columnGap\":\"{}px\",\"cursor\":\"{}\"{custom}}}",
        display_name(style.display),
        position_name(style.position),
        visibility_name(style.visibility),
        opacity_text(style.opacity),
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
        top,
        right,
        bottom,
        left,
        style.z_index,
        flex_direction_name(style.flex_direction),
        flex_wrap_name(style.flex_wrap),
        justify_name(style.justify_content),
        align_name(style.align_items),
        style.row_gap,
        style.column_gap,
        style.cursor.css_name(),
    )
}

/// `HTMLImageElement.naturalWidth`/`naturalHeight`/`complete` as JSON from the
/// Page's image cache, keyed by the element's `src` attribute. A source the
/// cache has not resolved yet reports `complete: false` and zero size; an
/// empty `src` is complete (as in a browser).
pub fn image_info_json(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> String {
    let src = dom.attr(node, "src").unwrap_or("").trim().to_string();
    let (mut width, mut height, mut known) = (0u32, 0u32, false);
    if !src.is_empty() {
        if let Some(images) = layout.images.as_ref() {
            known = images.is_known(&src);
            if let Some(image) = images.get(&src) {
                width = image.width;
                height = image.height;
            }
        }
    }
    let complete = src.is_empty() || known;
    format!(
        "{{\"src\":\"{}\",\"known\":{known},\"complete\":{complete},\"width\":{width},\"height\":{height}}}",
        json_escape(&src)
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
            pointer_events: true,
        });
    }
    let boxes = layout_boxes(dom, layout);
    boxes
        .iter()
        .find(|element_box| element_box.path == path)
        .cloned()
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
pub fn bounding_rect_json(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> String {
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
pub fn elements_from_point_json(
    dom: &Dom,
    layout: &LayoutBindings,
    x: i32,
    y: i32,
) -> String {
    let boxes = layout_boxes(dom, layout);
    let mut ids: Vec<NodeId> = Vec::new();
    let mut current = dom.element_at_point(boxes.as_slice(), x, y);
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
pub fn client_metrics_json(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> String {
    // In a browser the root element is the scrolling element: its client box is
    // the viewport, not the laid-out html box. jQuery's $(window).height() reads
    // documentElement.clientHeight, which had sized the Manager's desk canvas
    // to the html box height (job 00000458).
    let is_root = node == DOCUMENT
        || (dom.parent(node) == Some(DOCUMENT)
            && matches!(dom.tag(node), Some("html") | Some("body")));
    if is_root {
        return viewport_json(layout);
    }
    let (_, _, width, height) = bounding_rect_parts(dom, layout, node);
    let border = computed_style_for(dom, layout, node)
        .map(|style| style.border)
        .unwrap_or_default();
    let client_width = (width - border.left - border.right).max(0);
    let client_height = (height - border.top - border.bottom).max(0);
    format!("{{\"width\":{},\"height\":{}}}", client_width, client_height)
}

/// `window.innerWidth`/`innerHeight` as JSON.
pub fn viewport_json(layout: &LayoutBindings) -> String {
    let (width, height) = lock_viewport(layout);
    format!("{{\"width\":{},\"height\":{}}}", width, height)
}

/// `element.scrollWidth`/`scrollHeight` as JSON (scrollable content extent).
pub fn scroll_metrics_json(dom: &Dom, layout: &LayoutBindings, node: NodeId) -> String {
    let (width, height) = match element_box_for(dom, layout, node) {
        Some(element_box) => (element_box.scroll_width, element_box.scroll_height),
        None => (0, 0),
    };
    format!("{{\"width\":{},\"height\":{}}}", width, height)
}

/// Clamp a requested scroll offset to the element's scrollable extent.
pub fn clamped_scroll(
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
            Arc::new(AtomicU64::new(0)),
        )
    }

    #[test]
    fn computed_style_reports_visibility_and_opacity() {
        let dom = Dom::parse("<div id=\"v\"></div>");
        let v = dom.get_element_by_id("v").unwrap();
        let layout = bindings("#v { visibility: hidden; opacity: 0.5; }", 100, 40);
        let computed = computed_style_json(&dom, &layout, v);
        assert!(computed.contains("\"visibility\":\"hidden\""), "{computed}");
        assert!(computed.contains("\"opacity\":\"0.5\""), "{computed}");
        let plain = bindings("", 100, 40);
        let computed = computed_style_json(&dom, &plain, v);
        assert!(computed.contains("\"visibility\":\"visible\""), "{computed}");
        assert!(computed.contains("\"opacity\":\"1\""), "{computed}");
    }

    #[test]
    fn computed_style_reuses_filtered_sheet_and_follows_viewport_changes() {
        let dom = Dom::parse("<div id=\"v\"></div>");
        let v = dom.get_element_by_id("v").unwrap();
        let layout = bindings(
            "@media (max-width: 100px) { #v { color: #ff0000; } } \
             @media (min-width: 200px) { #v { color: #0000ff; } }",
            50,
            40,
        );
        let narrow = computed_style_json(&dom, &layout, v);
        assert!(narrow.contains("#ff0000ff"), "{narrow}");
        let again = computed_style_json(&dom, &layout, v);
        assert_eq!(narrow, again, "the filtered sheet serves repeated queries");
        *layout.viewport.lock().unwrap() = (300, 40);
        let wide = computed_style_json(&dom, &layout, v);
        assert!(wide.contains("#0000ffff"), "{wide}");
        *layout.stylesheet.lock().unwrap() = StyleSheet::parse("#v { color: #00ff00; }");
        layout.style_version.fetch_add(1, Ordering::Relaxed);
        let updated = computed_style_json(&dom, &layout, v);
        assert!(updated.contains("#00ff00ff"), "{updated}");
    }

    #[test]
    fn get_computed_style_uses_the_shared_style_cache() {
        let mut dom = Dom::parse("<div id=\"v\"></div>");
        let v = dom.get_element_by_id("v").unwrap();
        let cache = Arc::new(Mutex::new(crate::layout::StyleCache::default()));
        let layout = bindings("#v { color: #ff0000; }", 100, 40).with_style_cache(cache.clone());
        let first = computed_style_json(&dom, &layout, v);
        assert!(first.contains("#ff0000ff"), "{first}");
        {
            let guard = cache.lock().unwrap();
            assert_eq!((guard.hits, guard.misses), (0, 1));
        }
        let second = computed_style_json(&dom, &layout, v);
        assert_eq!(second, first);
        {
            let guard = cache.lock().unwrap();
            assert_eq!(
                (guard.hits, guard.misses),
                (1, 1),
                "a repeated getComputedStyle reuses the cached computed style"
            );
        }
        dom.set_attribute(v, "class", "other").unwrap();
        let third = computed_style_json(&dom, &layout, v);
        assert_eq!(third, first);
        {
            let guard = cache.lock().unwrap();
            assert_eq!(guard.misses, 2, "a style mutation invalidates the cache");
        }
    }

    #[test]
    fn image_info_reports_cached_natural_size_and_complete() {
        let dom = Dom::parse(
            "<img id=\"i\" src=\"/icons/a.svg\"><img id=\"e\" src=\"\">",
        );
        let i = dom.get_element_by_id("i").unwrap();
        let e = dom.get_element_by_id("e").unwrap();
        let layout = bindings("", 100, 40);
        let empty = image_info_json(&dom, &layout, e);
        assert!(empty.contains("\"complete\":true"), "{empty}");
        let missing = image_info_json(&dom, &layout, i);
        assert!(missing.contains("\"complete\":false"), "{missing}");
        assert!(missing.contains("\"width\":0"), "{missing}");
        let cache = crate::image_decode::ImageCache::new();
        cache.insert(
            "/icons/a.svg",
            Some(jawn_ui::ImageData {
                width: 18,
                height: 18,
                pixels: Vec::new(),
            }),
        );
        let layout = layout.with_images(cache);
        let ready = image_info_json(&dom, &layout, i);
        assert!(ready.contains("\"complete\":true"), "{ready}");
        assert!(ready.contains("\"width\":18"), "{ready}");
        assert!(ready.contains("\"height\":18"), "{ready}");
    }

    #[test]
    fn layout_cache_reuses_boxes_until_the_dom_or_viewport_changes() {
        let mut dom = Dom::parse("<div id=\"a\"></div>");
        let a = dom.get_element_by_id("a").unwrap();
        let layout = bindings("#a { width: 10px; height: 6px; }", 40, 40);
        assert_eq!(bounding_rect_parts(&dom, &layout, a), (0, 0, 10, 6));
        assert_eq!(layout.layout_runs(), 1);
        // Repeated metrics calls (the companion measures every frame) reuse the
        // layout instead of laying the whole page out each time.
        assert_eq!(bounding_rect_parts(&dom, &layout, a), (0, 0, 10, 6));
        assert_eq!(
            client_metrics_json(&dom, &layout, a),
            "{\"width\":10,\"height\":6}"
        );
        assert_eq!(layout.layout_runs(), 1, "no DOM change reuses the cached boxes");
        // A DOM mutation advances the revision and re-lays out.
        dom.set_attribute(a, "style", "width: 12px; height: 6px")
            .unwrap();
        assert_eq!(bounding_rect_parts(&dom, &layout, a), (0, 0, 12, 6));
        assert_eq!(layout.layout_runs(), 2, "a DOM change re-lays out");
        // A viewport change re-lays out too.
        *layout.viewport.lock().unwrap() = (60, 40);
        let _ = bounding_rect_parts(&dom, &layout, a);
        assert_eq!(layout.layout_runs(), 3);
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

    #[test]
    fn computed_style_reports_offsets_and_z_index() {
        let dom = Dom::parse("<div id=\"p\"></div>");
        let p = dom.get_element_by_id("p").unwrap();
        let layout = bindings(
            "#p { position: fixed; top: 85px; left: 12%; z-index: 7; }",
            100,
            40,
        );
        let computed = computed_style_json(&dom, &layout, p);
        assert!(computed.contains("\"top\":\"85px\""), "{computed}");
        assert!(computed.contains("\"left\":\"12px\""), "{computed}");
        assert!(computed.contains("\"zIndex\":\"7\""), "{computed}");

        // Fractional offsets parse (rounded to Length granularity) and
        // resolve against the viewport for a fixed box; z-index is not
        // clamped at 1000 (Manager windows stack at 40000+).
        let dom = Dom::parse("<div id=\"p\"></div>");
        let p = dom.get_element_by_id("p").unwrap();
        let layout = bindings(
            "#p { position: fixed; top: 12.5%; left: 30.5px; z-index: 50000; }",
            100,
            40,
        );
        let computed = computed_style_json(&dom, &layout, p);
        assert!(computed.contains("\"top\":\"5px\""), "{computed}");
        assert!(computed.contains("\"left\":\"31px\""), "{computed}");
        assert!(computed.contains("\"zIndex\":\"50000\""), "{computed}");
    }

    #[test]
    fn calc_height_resolves_against_the_containing_block() {
        let dom = Dom::parse(
            "<div id=\"p\" style=\"position: fixed; height: 200px; width: 50px\">\
             <div id=\"c\" style=\"height: calc(100% - 34px)\"></div>\
             </div>",
        );
        let c = dom.get_element_by_id("c").unwrap();
        let layout = bindings("", 100, 100);
        assert_eq!(bounding_rect_parts(&dom, &layout, c), (0, 0, 50, 166));
    }

    #[test]
    fn calc_height_resolves_against_a_static_parent_height() {
        let dom = Dom::parse(
            "<div id=\"p\" style=\"height: 200px; width: 50px\">\
             <div id=\"c\" style=\"height: calc(100% - 34px)\"></div>\
             </div>",
        );
        let c = dom.get_element_by_id("c").unwrap();
        let layout = bindings("", 100, 100);
        assert_eq!(bounding_rect_parts(&dom, &layout, c), (0, 0, 50, 166));
    }

    #[test]
    fn computed_style_reports_cursor_and_cursor_at_point_picks_the_pointer_events_box() {
        let dom = Dom::parse(
            "<div id=\"p\"><button id=\"b\">Go</button></div><div id=\"o\"></div>",
        );
        let button = dom.get_element_by_id("b").unwrap();
        let css = "#p { position: fixed; left: 0; top: 0; width: 100px; height: 100px; cursor: default; } button { cursor: pointer; } #o { position: fixed; left: 0; top: 0; width: 100px; height: 100px; pointer-events: none; cursor: help; }";
        let computed = computed_style_json(&dom, &bindings(css, 100, 100), button);
        assert!(computed.contains("\"cursor\":\"pointer\""), "{computed}");

        let document = dom.to_document();
        let sheet = StyleSheet::parse(css);
        let boxes = crate::layout::layout_element_boxes(&document, &sheet, 100, 100);
        let b_box = boxes
            .iter()
            .find(|row| dom.element_at_path(&row.path) == Some(button))
            .expect("button box");
        let (cx, cy) = (b_box.x + b_box.width / 2, b_box.y + b_box.height / 2);
        assert_eq!(cursor_at_point(&document, &sheet, &boxes, cx, cy), Some(Cursor::Pointer));
        assert_eq!(cursor_at_point(&document, &sheet, &boxes, 99, 99), Some(Cursor::Default));
    }
}
