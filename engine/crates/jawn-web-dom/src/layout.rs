//! Block/inline/flex layout and painting into the B retained scene.
//!
//! This first slice lays out normal-flow blocks (width from the containing
//! block, a declared `width` in pixels or percent, `min-width`/`max-width`
//! clamping, margins/padding/borders, optional `height`), flex
//! containers (`flex-direction` row/column and their reverses, `flex-wrap`,
//! `justify-content`,
//! `align-items`, `gap`, `flex-grow`/`flex-shrink`/`flex-basis`) and inline text
//! runs with simple whitespace collapsing and word wrapping; an inline element
//! paints its own background/border/padding box behind its run on each line
//! and an `inline-block` element is an atomic box on a line. Backgrounds and
//! borders become scene fills and text becomes scene text nodes, so the same
//! damage/idle/host machinery in `jawn-ui` presents `jawn-web` output.

use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::Arc;

use jawn_ui::{Color, FrameBuffer, ImageData, Node, Rect, Scene, TextAlign, GLYPH_HEIGHT};

use crate::anim::AnimationOverrides;
use jawn_web_text::bidi::{self, Direction, UnicodeBidi};
use crate::canvas::CanvasHub;
use crate::css::{PseudoElement, StyleSheet};
use jawn_web_text::html::{Document, Element, Node as HtmlNode};
use crate::image_decode::ImageCache;
use jawn_web_text::text::{self, TextEngine, TextPiece};
use crate::style::{
    compute_pseudo_style, compute_style, parse_color, AlignItems, BackgroundClip, BackgroundSize, BorderStyle, BoxSizing, Clear,
    ComputedStyle, ContentString, Display, Edges, FlexDirection, FlexWrap, FloatSide, GradientStop, GridAreas,
    GridAutoFlow, GridLine, GridTrack, Hyphens, JustifyContent, LinearGradient,
    JustifyItems, Length, LinearLength, LineHeight, ListStyle, MAX_GRID_TRACKS, ObjectFit, Overflow, Position,
    TabSize, TextDecoration, TextDecorationStyle, TextShadow, TextOverflow, TextTransform, TransformList,
    TransformOp, VerticalAlign, Visibility, WhiteSpace, WordBreak,
};

/// Layout one document into a retained scene of `width` × `height` pixels.
pub fn render_scene(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
) -> Scene {
    render_scene_with_canvases(document, stylesheet, width, height, None)
}

/// Where one `<canvas data-jawn-canvas>` node was placed during layout, with
/// the shared image buffer that node paints. A retained host can replace only
/// that node's image (and repaint its damage rect) when the page's DOM and
/// stylesheet did not change but its canvas did (A4.7 canvas-only frames).
#[derive(Clone, Debug)]
pub struct CanvasPlacement {
    pub canvas_id: u32,
    pub bounds: Rect,
    pub image: Arc<ImageData>,
}

/// One out-of-flow positioned element's laid-out paints plus the containing
/// block used for its layout, so its subtree can be relaid out in isolation
/// without a full page walk (job 00001038).
#[derive(Clone, Debug)]
pub struct PositionedRecord {
    pub z_index: i32,
    /// `(x, y, width, height)` of the containing block used in layout.
    pub containing: (i32, i32, i32, Option<i32>),
    /// Live DOM node id of the positioned ancestor that established
    /// `containing` (`0` for the viewport) (job 00001038 child cache).
    pub owner: u64,
    pub nodes: Vec<Node>,
}

/// Cached per-child block layout for incremental in-flow relayout (job
/// 00001038). `key` is `(stylesheet generation, width, height)`; `prepare`
/// clears the entries when that key changes.
#[derive(Default)]
pub struct ChildLayoutCache {
    pub key: Option<(u64, i32, i32)>,
    pub entries: HashMap<u64, CachedChildLayout>,
    /// Clean children reused in the last layout pass (diagnostics/tests).
    pub reused: usize,
}

impl ChildLayoutCache {
    pub fn prepare(&mut self, key: (u64, i32, i32)) {
        self.reused = 0;
        if self.key != Some(key) {
            self.key = Some(key);
            self.entries.clear();
        }
    }

    pub fn clear(&mut self) {
        self.key = None;
        self.entries.clear();
        self.reused = 0;
    }
}

/// One normal-flow block child's laid-out paints and box records, keyed by the
/// child element's live DOM node id (job 00001038).
#[derive(Clone)]
pub struct CachedChildLayout {
    pub origin: (i32, i32),
    pub width: i32,
    pub outer_height: i32,
    pub nodes: Vec<Node>,
    pub boxes: Vec<(u64, Rect)>,
    pub scrolls: Vec<(u64, (i32, i32))>,
    pub transforms: Vec<(u64, jawn_ui::Affine2D)>,
    pub pointer_events: Vec<(u64, bool)>,
    /// Out-of-flow positioned blocks laid out inside this child's subtree:
    /// `(dom_node, z_index, containing_block, containing_owner, paints)` so a
    /// reused child restores them for the SceneCache layer patches (job
    /// 00001038).
    pub positioned: Vec<(u64, i32, (i32, i32, i32, Option<i32>), u64, Vec<Node>)>,
    /// 128-bit digest of the computed styles (element and `::before`/`::after`)
    /// of this child and its whole subtree when it was cached (job 00001357,
    /// compact digest per job 00001393). A reuse recomputes the digest and
    /// reuses only on an exact match, so an ancestor attribute or class change
    /// still relayouts any subtree whose style changed while the cache keeps no
    /// `ComputedStyle` copies per descendant.
    pub styles: Option<u128>,
}

/// In-flow incremental relayout context carried through one layout pass.
pub struct IncrementalCtx<'a> {
    pub cache: &'a mut ChildLayoutCache,
    pub dirty: Option<&'a std::collections::HashSet<u64>>,
    pub positioned_seen: std::cell::Cell<u32>,
    pub float_seen: std::cell::Cell<u32>,
    /// True when the stylesheet has any `::before` / `::after` rule, so pseudo
    /// styles join the incremental reuse guard (job 00001357). A sheet without
    /// pseudo rules never paints generated content, so checking pseudo styles
    /// would only cost cascade time.
    pub pseudo_rules: bool,
}

/// True when any selector in the sheet or the house user rules targets a
/// `::before` / `::after` pseudo-element.
fn sheet_has_pseudo_rules(sheet: &StyleSheet) -> bool {
    sheet
        .rules
        .iter()
        .chain(sheet.user_rules.iter())
        .any(|rule| rule.selectors.iter().any(|selector| selector.pseudo.is_some()))
}

fn collect_subtree_elements<'e>(element: &'e Element, out: &mut HashMap<u64, &'e Element>) {
    out.insert(element.dom_node, element);
    for node in &element.children {
        if let HtmlNode::Element(child) = node {
            collect_subtree_elements(child, out);
        }
    }
}

fn collect_subtree_ptr_doms(element: &Element, out: &mut HashMap<usize, u64>) {
    out.insert(element as *const Element as usize, element.dom_node);
    for node in &element.children {
        if let HtmlNode::Element(child) = node {
            collect_subtree_ptr_doms(child, out);
        }
    }
}

/// Like [`render_scene`], also painting `<canvas data-jawn-canvas="N">`
/// elements from the page's canvas hub.
pub fn render_scene_with_canvases(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
) -> Scene {
    render_scene_with_images(document, stylesheet, width, height, canvases, None)
}

/// Like [`render_scene_with_images`], with running CSS animation overrides.
pub fn render_scene_with_images_and_animations(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
) -> Scene {
    render_scene_with_canvas_slots_and_images_and_animations(
        document,
        stylesheet,
        width,
        height,
        canvases,
        images,
        animations,
    )
    .0
}

/// The first element with `tag` under `nodes`, depth-first.
fn find_first_tag<'a>(nodes: &'a [HtmlNode], tag: &str) -> Option<&'a Element> {
    for node in nodes {
        if let HtmlNode::Element(element) = node {
            if element.tag == tag {
                return Some(element);
            }
            if let Some(found) = find_first_tag(&element.children, tag) {
                return Some(found);
            }
        }
    }
    None
}

/// The canvas background a browser paints behind the page: html's background
/// when it paints one, else body's, else white. The boxes themselves still
/// paint their own backgrounds, so a body shorter than the viewport keeps the
/// propagated colour below it.
fn canvas_background(document: &Document, sheet: &StyleSheet) -> Color {
    let initial = ComputedStyle::initial();
    let html = find_first_tag(&document.children, "html");
    let html_style = html.map(|element| compute_style(element, &[], &initial, sheet));
    if let Some(color) = html_style
        .as_ref()
        .and_then(|style| style.background)
        .filter(|color| color.a > 0)
    {
        return color;
    }
    let body = html
        .and_then(|element| find_first_tag(&element.children, "body"))
        .or_else(|| find_first_tag(&document.children, "body"));
    if let Some(body) = body {
        let parent = html_style.unwrap_or_else(|| ComputedStyle::initial());
        let ancestors: Vec<&Element> = html.into_iter().collect();
        let body_style = compute_style(body, &ancestors, &parent, sheet);
        if let Some(color) = body_style.background.filter(|color| color.a > 0) {
            return color;
        }
    }
    Color::WHITE
}

/// Like [`render_scene_with_canvases`], also painting `<img src>` and CSS
/// background images resolved through `images` (a Page's fetched/decoded
/// cache).
pub fn render_scene_with_images(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
) -> Scene {
    render_scene_with_canvas_slots_and_images(
        document,
        stylesheet,
        width,
        height,
        canvases,
        images,
    )
    .0
}

/// Like [`render_scene_with_canvases`], also returning each live canvas node's
/// scene placement so a retained host can refresh canvas pixels in place.
pub fn render_scene_with_canvas_slots(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
) -> (Scene, Vec<CanvasPlacement>) {
    render_scene_with_canvas_slots_and_images(document, stylesheet, width, height, canvases, None)
}

/// Like [`render_scene_with_canvas_slots`], also painting cached page images
/// for `<img src>` and CSS `url(...)`.
pub fn render_scene_with_canvas_slots_and_images(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
) -> (Scene, Vec<CanvasPlacement>) {
    render_scene_with_canvas_slots_and_images_and_animations(
        document,
        stylesheet,
        width,
        height,
        canvases,
        images,
        None,
    )
}

/// Like [`render_scene_with_canvas_slots_and_images`], with running CSS
/// animation overrides keyed by DOM node id.
pub fn render_scene_with_canvas_slots_and_images_and_animations(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
) -> (Scene, Vec<CanvasPlacement>) {
    let width = width.max(1);
    let height = height.max(1);
    let filtered = stylesheet.for_viewport(width, height);
    render_scene_with_filtered_stylesheet(
        document,
        &filtered,
        width,
        height,
        canvases,
        images,
        animations,
    )
}

/// Like [`render_scene_with_canvas_slots_and_images_and_animations`], for a
/// stylesheet already filtered for the viewport (see
/// [`StyleSheet::for_viewport`]). The live host caches that sheet so a 1 Hz
/// DOM change does not clone and re-index the whole stylesheet each frame.
pub fn render_scene_with_filtered_stylesheet(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
) -> (Scene, Vec<CanvasPlacement>) {
    render_scene_with_filtered_stylesheet_and_style_cache(
        document,
        filtered,
        width,
        height,
        canvases,
        images,
        animations,
        None,
    )
}

/// Like [`render_scene_with_filtered_stylesheet`], sharing a computed-style
/// cache across layout passes so a text-only DOM update reuses every element's
/// resolved style instead of re-running the CSS cascade.
pub fn render_scene_with_filtered_stylesheet_and_style_cache(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
    style_cache: Option<&std::sync::Mutex<StyleCache>>,
) -> (Scene, Vec<CanvasPlacement>) {
    let width = width.max(1);
    let height = height.max(1);
    let mut nodes = Vec::new();
    // CSS propagates html's background, else body's, to the whole canvas; the
    // default browser canvas is white when neither paints one (job 00000447:
    // the Manager body is dark but the page painted white around its boxes).
    nodes.push(Node::fill(
        Rect::new(0, 0, width, height),
        canvas_background(document, filtered),
    ));
    let mut slots = Vec::new();
    let mut layout = Layout {
        sheet: filtered,
        style_cache,
        floats: RefCell::new(FloatContext::new()),
        pending_marker: None,
        positioned: None,
        parent_height: None,
        recorder: BoxRecorder::disabled(),
        canvases,
        canvas_slots: Some(&mut slots),
        images,
        viewport: (width, height),
        animations,
        incremental: None,
    };
    let root_style = ComputedStyle::initial();
    layout.layout_children(
        &document.children,
        0,
        0,
        width,
        &[],
        &root_style,
        None,
        None,
        &mut nodes,
    );
    let mut scene = Scene::new();
    for node in nodes {
        scene.insert(node);
    }
    (scene, slots)
}

/// Like [`render_scene_with_filtered_stylesheet_and_style_cache`], also
/// returning the element hit-test boxes recorded during the same layout pass
/// (job 00000968: input hit-testing reuses the scene's layout instead of
/// paying a second full layout pass).
pub fn render_scene_and_boxes_with_filtered_stylesheet_and_style_cache(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
    style_cache: Option<&std::sync::Mutex<StyleCache>>,
) -> (Scene, Vec<CanvasPlacement>, Vec<ElementBox>) {
    let (scene, slots, boxes, _) =
        render_scene_boxes_and_positioned_blocks_with_filtered_stylesheet_and_style_cache(
            document,
            filtered,
            width,
            height,
            canvases,
            images,
            animations,
            style_cache,
        );
    (scene, slots, boxes)
}

/// Like [`render_scene_and_boxes_with_filtered_stylesheet_and_style_cache`],
/// also returning the scene paints laid out for each out-of-flow positioned
/// element (keyed by live DOM node id), so the host's SceneCache can drop a
/// hidden layer without relaying out the whole page (job 00001001).
pub fn render_scene_boxes_and_positioned_blocks_with_filtered_stylesheet_and_style_cache(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
    style_cache: Option<&std::sync::Mutex<StyleCache>>,
) -> (
    Scene,
    Vec<CanvasPlacement>,
    Vec<ElementBox>,
    HashMap<u64, PositionedRecord>,
) {
    render_scene_boxes_and_positioned_blocks_with_cache(
        document,
        filtered,
        width,
        height,
        canvases,
        images,
        animations,
        style_cache,
        None,
        None,
    )
}

/// Like [`render_scene_boxes_and_positioned_blocks_with_filtered_stylesheet_and_style_cache`],
/// with an optional per-child layout cache and the set of dirty DOM node ids
/// for incremental in-flow relayout (job 00001038).
pub fn render_scene_boxes_and_positioned_blocks_with_cache(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
    style_cache: Option<&std::sync::Mutex<StyleCache>>,
    child_cache: Option<&mut ChildLayoutCache>,
    dirty: Option<&std::collections::HashSet<u64>>,
) -> (
    Scene,
    Vec<CanvasPlacement>,
    Vec<ElementBox>,
    HashMap<u64, PositionedRecord>,
) {
    let width = width.max(1);
    let height = height.max(1);
    let mut nodes = Vec::new();
    nodes.push(Node::fill(
        Rect::new(0, 0, width, height),
        canvas_background(document, filtered),
    ));
    let mut slots = Vec::new();
    let mut layout = Layout {
        sheet: filtered,
        style_cache,
        floats: RefCell::new(FloatContext::new()),
        pending_marker: None,
        positioned: None,
        parent_height: None,
        recorder: BoxRecorder::recording(),
        canvases,
        canvas_slots: Some(&mut slots),
        images,
        viewport: (width, height),
        animations,
        incremental: child_cache.map(|cache| IncrementalCtx {
            cache,
            dirty,
            positioned_seen: std::cell::Cell::new(0),
            float_seen: std::cell::Cell::new(0),
            pseudo_rules: sheet_has_pseudo_rules(filtered),
        }),
    };
    let root_style = ComputedStyle::initial();
    layout.layout_children(
        &document.children,
        0,
        0,
        width,
        &[],
        &root_style,
        None,
        None,
        &mut nodes,
    );
    let boxes = finish_element_boxes(&layout.recorder, document);
    let positioned_blocks = layout.recorder.finish_positioned_blocks();
    let mut scene = Scene::new();
    for node in nodes {
        scene.insert(node);
    }
    (scene, slots, boxes, positioned_blocks)
}

/// The computed `(display is none, position is absolute or fixed)` for the
/// snapshot element whose live DOM node id is `dom_node`; `None` when that
/// element is not in the snapshot. Used by the host's SceneCache to recognise
/// a hidden out-of-flow layer it can drop without a full relayout (job
/// 00001001).
pub fn element_hidden_and_out_of_flow(
    document: &Document,
    filtered: &StyleSheet,
    dom_node: u64,
) -> Option<(bool, bool)> {
    fn walk<'a>(
        children: &'a [HtmlNode],
        ancestors: &mut Vec<&'a Element>,
        parent: &ComputedStyle,
        sheet: &StyleSheet,
        target: u64,
    ) -> Option<(bool, bool)> {
        for node in children {
            if let HtmlNode::Element(element) = node {
                let style = compute_style(element, ancestors.as_slice(), parent, sheet);
                if element.dom_node == target {
                    return Some((
                        style.display == Display::None,
                        matches!(style.position, Position::Absolute | Position::Fixed),
                    ));
                }
                ancestors.push(element);
                let found = walk(&element.children, ancestors, &style, sheet, target);
                ancestors.pop();
                if found.is_some() {
                    return found;
                }
            }
        }
        None
    }
    let mut ancestors: Vec<&Element> = Vec::new();
    let root = ComputedStyle::initial();
    walk(&document.children, &mut ancestors, &root, filtered, dom_node)
}

/// Computed flow facts for one snapshot element (job 00001038).
#[derive(Clone, Copy, Debug)]
pub struct FlowInfo {
    /// The element itself is `display: none`.
    pub hidden: bool,
    /// The element or any ancestor is `display: none`, so it paints nothing.
    pub in_hidden_subtree: bool,
    /// `position: absolute | fixed`.
    pub out_of_flow: bool,
    /// `position: fixed` (its containing block is the viewport).
    pub fixed: bool,
    /// The element's `z-index`.
    pub z_index: i32,
    /// Some ancestor establishes a containing block (`position` not static).
    pub positioned_ancestor: bool,
}

/// Flow facts for the snapshot element whose live DOM node id is `dom_node`.
pub fn element_flow_info(
    document: &Document,
    filtered: &StyleSheet,
    dom_node: u64,
) -> Option<FlowInfo> {
    fn walk<'a>(
        children: &'a [HtmlNode],
        ancestors: &mut Vec<&'a Element>,
        parent: &ComputedStyle,
        sheet: &StyleSheet,
        ancestor_hidden: bool,
        ancestor_positioned: bool,
        target: u64,
    ) -> Option<FlowInfo> {
        for node in children {
            if let HtmlNode::Element(element) = node {
                let style = compute_style(element, ancestors.as_slice(), parent, sheet);
                let hidden = style.display == Display::None;
                if element.dom_node == target {
                    return Some(FlowInfo {
                        hidden,
                        in_hidden_subtree: ancestor_hidden || hidden,
                        out_of_flow: matches!(style.position, Position::Absolute | Position::Fixed),
                        fixed: matches!(style.position, Position::Fixed),
                        z_index: style.z_index,
                        positioned_ancestor: ancestor_positioned,
                    });
                }
                ancestors.push(element);
                let positioned = matches!(
                    style.position,
                    Position::Relative | Position::Absolute | Position::Sticky | Position::Fixed
                );
                let found = walk(
                    &element.children,
                    ancestors,
                    &style,
                    sheet,
                    ancestor_hidden || hidden,
                    ancestor_positioned || positioned,
                    target,
                );
                ancestors.pop();
                if found.is_some() {
                    return found;
                }
            }
        }
        None
    }
    let mut ancestors: Vec<&Element> = Vec::new();
    let root = ComputedStyle::initial();
    walk(&document.children, &mut ancestors, &root, filtered, false, false, dom_node)
}

/// The live DOM node ids from the document root down to `dom_node`
/// (inclusive), or `None` when the snapshot has no such element.
pub fn element_dom_node_chain(document: &Document, dom_node: u64) -> Option<Vec<u64>> {
    fn walk(children: &[HtmlNode], path: &mut Vec<u64>, target: u64) -> bool {
        for node in children {
            if let HtmlNode::Element(element) = node {
                path.push(element.dom_node);
                if element.dom_node == target {
                    return true;
                }
                if walk(&element.children, path, target) {
                    return true;
                }
                path.pop();
            }
        }
        false
    }
    let mut path = Vec::new();
    if walk(&document.children, &mut path, dom_node) {
        Some(path)
    } else {
        None
    }
}

/// The element-index path (matching `ElementBox::path`) of the snapshot
/// element whose live DOM node id is `dom_node` (job 00001038 incremental
/// show of an absolutely positioned layer).
pub fn element_box_path(document: &Document, dom_node: u64) -> Option<Vec<usize>> {
    fn walk(children: &[HtmlNode], path: &mut Vec<usize>, target: u64) -> bool {
        let mut index = 0usize;
        for node in children {
            if let HtmlNode::Element(element) = node {
                path.push(index);
                if element.dom_node == target {
                    return true;
                }
                if walk(&element.children, path, target) {
                    return true;
                }
                path.pop();
                index += 1;
            }
        }
        false
    }
    let mut path = Vec::new();
    if walk(&document.children, &mut path, dom_node) {
        Some(path)
    } else {
        None
    }
}

/// The live DOM node id of the nearest ancestor of `dom_node` that establishes
/// an absolute containing block (`position` not `static`), or `None` when the
/// element has no positioned ancestor (job 00001038 incremental show).
pub fn positioned_ancestor_dom_node(
    document: &Document,
    filtered: &StyleSheet,
    dom_node: u64,
) -> Option<u64> {
    fn walk<'a>(
        children: &'a [HtmlNode],
        ancestors: &mut Vec<&'a Element>,
        parent: &ComputedStyle,
        sheet: &StyleSheet,
        nearest: Option<u64>,
        target: u64,
    ) -> Option<Option<u64>> {
        for node in children {
            if let HtmlNode::Element(element) = node {
                let style = compute_style(element, ancestors.as_slice(), parent, sheet);
                if element.dom_node == target {
                    return Some(nearest);
                }
                let positioned = matches!(
                    style.position,
                    Position::Relative | Position::Absolute | Position::Sticky | Position::Fixed
                );
                let next = if positioned { Some(element.dom_node) } else { nearest };
                ancestors.push(element);
                let found = walk(&element.children, ancestors, &style, sheet, next, target);
                ancestors.pop();
                if found.is_some() {
                    return found;
                }
            }
        }
        None
    }
    let mut ancestors: Vec<&Element> = Vec::new();
    let root = ComputedStyle::initial();
    walk(&document.children, &mut ancestors, &root, filtered, None, dom_node)?
}

/// The containing block `(x, y, width, height)` an absolutely positioned
/// element uses when its nearest positioned ancestor is `ancestor_dom_node`:
/// that ancestor's content box from its laid-out border box `border_box`
/// (job 00001038 incremental show). `height` is `Some` only when the ancestor
/// declares a definite pixel height, mirroring the layout's `PositionedBlock`.
/// Returns `None` when the box cannot be derived without layout (percentage
/// padding, or a percentage/calc/replaced/aspect height), falling back to a
/// full rebuild.
pub fn positioned_ancestor_containing_block(
    document: &Document,
    filtered: &StyleSheet,
    ancestor_dom_node: u64,
    border_box: (i32, i32, i32, i32),
) -> Option<(i32, i32, i32, Option<i32>)> {
    fn walk<'a>(
        children: &'a [HtmlNode],
        ancestors: &mut Vec<&'a Element>,
        parent: &ComputedStyle,
        sheet: &StyleSheet,
        target: u64,
    ) -> Option<ComputedStyle> {
        for node in children {
            if let HtmlNode::Element(element) = node {
                let style = compute_style(element, ancestors.as_slice(), parent, sheet);
                if element.dom_node == target {
                    return Some(style);
                }
                ancestors.push(element);
                let found = walk(&element.children, ancestors, &style, sheet, target);
                ancestors.pop();
                if found.is_some() {
                    return found;
                }
            }
        }
        None
    }
    let mut ancestors: Vec<&Element> = Vec::new();
    let root = ComputedStyle::initial();
    let style = walk(&document.children, &mut ancestors, &root, filtered, ancestor_dom_node)?;
    let pct = style.padding_percent;
    if pct.top != 0 || pct.right != 0 || pct.bottom != 0 || pct.left != 0 {
        return None;
    }
    if style.height_percent.is_some()
        || style.height_calc.is_some()
        || style.replaced_intrinsic_size.is_some()
        || style.aspect_ratio.is_some()
    {
        return None;
    }
    let (bx, by, bw, _bh) = border_box;
    let padding = resolve_edges(style.padding, style.padding_percent, 0);
    let border = style.border;
    let x = bx + border.left + padding.left;
    let y = by + border.top + padding.top;
    let width = (bw - border.left - border.right - padding.left - padding.right).max(0);
    let inset = border.top + border.bottom + padding.top + padding.bottom;
    let height = style.height.map(|h| {
        if style.box_sizing == BoxSizing::BorderBox {
            (h - inset).max(0)
        } else {
            h.max(0)
        }
    });
    Some((x, y, width, height))
}

/// One out-of-flow positioned element laid out in isolation (job 00001038).
pub struct PositionedSubtree {
    pub nodes: Vec<Node>,
    pub slots: Vec<CanvasPlacement>,
    pub z_index: i32,
}

/// Lay out only an `position: absolute | fixed` element's subtree against
/// `containing` for the host's incremental SceneCache show/relayout path (job
/// 00001038). `containing` is the recorded containing block for an owned
/// element; `None` uses the viewport for a fixed element or an absolute one
/// with no positioned ancestor. Returns `None` unless the element exists, is
/// visible, is out-of-flow, and has a resolvable horizontal and vertical
/// offset (its static position would need the flow).
pub fn relayout_positioned_subtree(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    dom_node: u64,
    containing: Option<(i32, i32, i32, Option<i32>)>,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
    style_cache: Option<&std::sync::Mutex<StyleCache>>,
) -> Option<PositionedSubtree> {
    fn locate<'a>(
        children: &'a [HtmlNode],
        ancestors: &mut Vec<&'a Element>,
        parent: &ComputedStyle,
        sheet: &StyleSheet,
        target: u64,
    ) -> Option<(&'a Element, ComputedStyle, Vec<&'a Element>)> {
        for node in children {
            if let HtmlNode::Element(element) = node {
                let style = compute_style(element, ancestors.as_slice(), parent, sheet);
                if element.dom_node == target {
                    return Some((element, style, ancestors.clone()));
                }
                ancestors.push(element);
                let found = locate(&element.children, ancestors, &style, sheet, target);
                ancestors.pop();
                if found.is_some() {
                    return found;
                }
            }
        }
        None
    }
    let width = width.max(1);
    let height = height.max(1);
    let mut ancestors: Vec<&Element> = Vec::new();
    let root = ComputedStyle::initial();
    let (element, style, chain) =
        locate(&document.children, &mut ancestors, &root, filtered, dom_node)?;
    if style.display == Display::None
        || !matches!(style.position, Position::Absolute | Position::Fixed)
    {
        return None;
    }
    let (cx, cy, cw, ch) = match containing {
        Some(containing) => containing,
        // Callers only pass `None` for a fixed element or an absolute one with
        // no positioned ancestor: both use the viewport as containing block.
        None => (0, 0, width, Some(height)),
    };
    let vertical_basis = ch.unwrap_or(cw);
    let left = style.left.map(|value| resolve_offset_length(value, cw));
    let right = style.right.map(|value| resolve_offset_length(value, cw));
    let top = style.top.map(|value| resolve_offset_length(value, vertical_basis));
    let bottom = style.bottom.map(|value| resolve_offset_length(value, vertical_basis));
    if left.is_none() && right.is_none() {
        return None;
    }
    if top.is_none() && bottom.is_none() {
        return None;
    }
    let mut positioned_style = style;
    if style.width.is_none() && left.is_some() && right.is_some() {
        let stretched =
            (cw - left.unwrap_or(0) - right.unwrap_or(0) - outer_horizontal(&style, cw)).max(0);
        positioned_style.width = Some(Length::Px(stretched));
    }
    if style.height.is_none() && top.is_some() && bottom.is_some() {
        if let Some(containing_height) = ch {
            let stretched = (containing_height
                - top.unwrap_or(0)
                - bottom.unwrap_or(0)
                - outer_vertical(&style, containing_height))
                .max(0);
            positioned_style.height = Some(stretched);
        }
    }
    let mut slots = Vec::new();
    let mut layout = Layout {
        sheet: filtered,
        style_cache,
        floats: RefCell::new(FloatContext::new()),
        pending_marker: None,
        positioned: None,
        parent_height: None,
        recorder: BoxRecorder::disabled(),
        canvases,
        canvas_slots: Some(&mut slots),
        images,
        viewport: (width, height),
        animations,
        incremental: None,
    };
    let atomic = layout.inline_block_atomic(element, &chain, &positioned_style, cw);
    let ax = if let Some(left) = left {
        cx + left
    } else if let Some(right) = right {
        cx + cw - right - atomic.width
    } else {
        return None;
    };
    let ay = if let Some(top) = top {
        cy + top
    } else if let Some(bottom) = bottom {
        cy + ch.unwrap_or(0) - bottom - atomic.height
    } else {
        return None;
    };
    let mut nodes = atomic.nodes;
    if ax != 0 || ay != 0 {
        for node in &mut nodes {
            shift_node(node, ax, ay);
        }
    }
    Some(PositionedSubtree {
        nodes,
        slots,
        z_index: style.z_index,
    })
}

/// Render a document into a CPU frame (the fallback target).
pub fn render_frame(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
) -> FrameBuffer {
    render_frame_with_canvases(document, stylesheet, width, height, None)
}

/// Like [`render_frame`], also painting `<canvas data-jawn-canvas="N">`
/// elements from the page's canvas hub.
pub fn render_frame_with_canvases(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
) -> FrameBuffer {
    render_frame_with_images(document, stylesheet, width, height, canvases, None)
}

/// Like [`render_frame_with_canvases`], also painting cached page images.
pub fn render_frame_with_images(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
) -> FrameBuffer {
    render_frame_with_images_and_animations(
        document,
        stylesheet,
        width,
        height,
        canvases,
        images,
        None,
    )
}

/// Like [`render_frame_with_images`], with running CSS animation overrides.
pub fn render_frame_with_images_and_animations(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
) -> FrameBuffer {
    let width = width.max(1);
    let height = height.max(1);
    let scene = render_scene_with_canvas_slots_and_images_and_animations(
        document,
        stylesheet,
        width,
        height,
        canvases,
        images,
        animations,
    )
    .0;
    let mut frame = FrameBuffer::new(width as u32, height as u32);
    scene.paint(&mut frame);
    frame
}

/// Like [`render_frame_with_images_and_animations`], for a stylesheet already
/// filtered for the viewport.
pub fn render_frame_with_filtered_stylesheet(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
) -> FrameBuffer {
    render_frame_with_filtered_stylesheet_and_style_cache(
        document,
        filtered,
        width,
        height,
        canvases,
        images,
        animations,
        None,
    )
}

/// Like [`render_frame_with_filtered_stylesheet`], with a shared style cache.
pub fn render_frame_with_filtered_stylesheet_and_style_cache(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    canvases: Option<&CanvasHub>,
    images: Option<&ImageCache>,
    animations: Option<&AnimationOverrides>,
    style_cache: Option<&std::sync::Mutex<StyleCache>>,
) -> FrameBuffer {
    let width = width.max(1);
    let height = height.max(1);
    let scene = render_scene_with_filtered_stylesheet_and_style_cache(
        document,
        filtered,
        width,
        height,
        canvases,
        images,
        animations,
        style_cache,
    )
    .0;
    let mut frame = FrameBuffer::new(width as u32, height as u32);
    scene.paint(&mut frame);
    frame
}

/// The laid-out document height for a given viewport width.
pub fn document_height(document: &Document, stylesheet: &StyleSheet, width: i32) -> i32 {
    let width = width.max(1);
    let mut nodes = Vec::new();
    let filtered = stylesheet.for_viewport(width, 0);
    let mut layout = Layout {
        sheet: &filtered,
        style_cache: None,
        floats: RefCell::new(FloatContext::new()),
        pending_marker: None,
        positioned: None,
        parent_height: None,
        recorder: BoxRecorder::disabled(),
        canvases: None,
        canvas_slots: None,
        images: None,
        viewport: (width, 0),
        animations: None,
        incremental: None,
    };
    let root_style = ComputedStyle::initial();
    layout.layout_children(
        &document.children,
        0,
        0,
        width.max(1),
        &[],
        &root_style,
        None,
        None,
        &mut nodes,
    )
}

/// A clip rectangle restricted to the axes that clip.
fn clip_rect(
    inner_x: i32,
    inner_y: i32,
    inner_width: i32,
    inner_height: i32,
    clip_x: bool,
    clip_y: bool,
) -> Rect {
    const FAR: i32 = 1 << 20;
    let x = if clip_x { inner_x } else { -FAR };
    let y = if clip_y { inner_y } else { -FAR };
    let width = if clip_x { inner_width } else { FAR * 2 };
    let height = if clip_y { inner_height } else { FAR * 2 };
    Rect::new(x, y, width, height)
}

fn input_kind(element: &Element) -> String {
    element.attr("type").unwrap_or("text").to_ascii_lowercase()
}

fn is_checkable_control(element: &Element) -> bool {
    element.tag == "input" && matches!(input_kind(element).as_str(), "checkbox" | "radio")
}

fn collect_options<'a>(nodes: &'a [HtmlNode], out: &mut Vec<&'a Element>) {
    for node in nodes {
        if let HtmlNode::Element(element) = node {
            if element.tag == "option" {
                out.push(element);
            } else {
                collect_options(&element.children, out);
            }
        }
    }
}

fn select_label(select: &Element) -> Option<String> {
    let mut options = Vec::new();
    collect_options(&select.children, &mut options);
    let multiple = select.attr("multiple").is_some();
    let chosen: Vec<&Element> = options
        .iter()
        .copied()
        .filter(|option| option.attr("selected").is_some())
        .collect();
    if chosen.is_empty() {
        if multiple {
            return Some(String::new());
        }
        return options.first().map(|option| option.text_content());
    }
    Some(
        chosen
            .iter()
            .map(|option| option.text_content())
            .collect::<Vec<_>>()
            .join(", "),
    )
}

/// Placeholder text an empty text-like `input` or `textarea` shows instead of
/// a value: its `placeholder` attribute when present and non-empty.
fn control_placeholder(element: &Element) -> Option<String> {
    let text = element.attr("placeholder")?;
    if text.is_empty() {
        return None;
    }
    match element.tag.as_str() {
        "input" => {
            let kind = input_kind(element);
            let text_like = !matches!(
                kind.as_str(),
                "checkbox"
                    | "radio"
                    | "hidden"
                    | "range"
                    | "color"
                    | "file"
                    | "submit"
                    | "reset"
                    | "button"
                    | "image"
            );
            if text_like && element.attr("value").map_or(true, |value| value.is_empty()) {
                Some(text.to_string())
            } else {
                None
            }
        }
        "textarea" => {
            if element.text_content().is_empty() {
                Some(text.to_string())
            } else {
                None
            }
        }
        _ => None,
    }
}

/// The caret position (character index) baked into a live layout snapshot
/// for the focused text-entry control.
fn control_caret(element: &Element) -> Option<usize> {
    element.attr("data-jawnos-live-caret")?.trim().parse::<usize>().ok()
}

/// The text a form control paints inside its box (input value/label, select
/// option); `None` for controls that paint their own children or a check mark.
fn control_label(element: &Element) -> Option<String> {
    match element.tag.as_str() {
        "input" => {
            let kind = input_kind(element);
            if matches!(
                kind.as_str(),
                "checkbox" | "radio" | "hidden" | "range" | "color"
            ) {
                return None;
            }
            let value = element.attr("value");
            Some(match kind.as_str() {
                "submit" => value.unwrap_or("Submit").to_string(),
                "reset" => value.unwrap_or("Reset").to_string(),
                "button" | "image" => value.unwrap_or("").to_string(),
                "password" => "*".repeat(value.unwrap_or("").chars().count()),
                "file" => value
                    .filter(|value| !value.is_empty())
                    .unwrap_or("Choose File")
                    .to_string(),
                _ => value.unwrap_or("").to_string(),
            })
        }
        "select" => select_label(element),
        "textarea" => {
            if element.text_content().is_empty() {
                Some(String::new())
            } else {
                None
            }
        }
        "progress" | "meter" => Some(String::new()),
        "img" => element
            .attr("alt")
            .map(str::trim)
            .filter(|alt| !alt.is_empty())
            .map(str::to_string),
        _ => None,
    }
}

/// Truncate an `alt` label to the content box width (no ellipsis).
fn fit_alt_text(text: &str, max_width: i32, scale: i32, family: &str) -> String {
    if max_width <= 0 {
        return String::new();
    }
    let engine = text::engine_for(family);
    let mut out = String::new();
    for ch in text.chars() {
        let mut candidate = out.clone();
        candidate.push(ch);
        if engine.width(&candidate, scale) > max_width {
            break;
        }
        out = candidate;
    }
    out
}

fn attr_number(element: &Element, name: &str) -> Option<f64> {
    element
        .attr(name)
        .and_then(|value| value.trim().parse::<f64>().ok())
        .filter(|value| value.is_finite())
}

fn control_fraction(value: f64, min: f64, max: f64) -> f64 {
    if !(max > min) {
        return 0.0;
    }
    ((value - min) / (max - min)).clamp(0.0, 1.0)
}

/// Paint the value-dependent parts of form controls: range track/thumb,
/// colour swatch, progress and meter bars. The control box, background and
/// border come from the UA defaults and the cascade.
fn paint_control_extras(
    element: &Element,
    style: &ComputedStyle,
    content_x: i32,
    content_y: i32,
    content_width: i32,
    content_height: i32,
    out: &mut Vec<Node>,
) {
    let kind = match element.tag.as_str() {
        "input" => input_kind(element),
        "progress" | "meter" => element.tag.clone(),
        _ => return,
    };
    match kind.as_str() {
        "range" => {
            let min = attr_number(element, "min").unwrap_or(0.0);
            let max = attr_number(element, "max").unwrap_or(100.0);
            let value = attr_number(element, "value").unwrap_or(min);
            let fraction = control_fraction(value, min, max);
            let track_height = (content_height / 3).clamp(2, 6);
            let track_y = content_y + (content_height - track_height) / 2;
            out.push(Node::fill(
                Rect::new(content_x, track_y, content_width, track_height),
                Color::rgba(180, 180, 180, 255),
            ));
            let thumb_width = content_height.clamp(6, 14).min(content_width.max(1));
            let travel = (content_width - thumb_width).max(0);
            let thumb_x = content_x + (fraction * travel as f64).round() as i32;
            out.push(Node::fill(
                Rect::new(thumb_x, content_y, thumb_width, content_height),
                style.color,
            ));
        }
        "color" => {
            let colour = element
                .attr("value")
                .and_then(parse_color)
                .unwrap_or(Color::BLACK);
            out.push(Node::fill(
                Rect::new(content_x, content_y, content_width, content_height),
                colour,
            ));
        }
        "progress" | "meter" => {
            let (min, max, value) = if kind == "progress" {
                let max = attr_number(element, "max").unwrap_or(1.0).max(0.0);
                (0.0, max, attr_number(element, "value"))
            } else {
                let min = attr_number(element, "min").unwrap_or(0.0);
                let max = attr_number(element, "max").unwrap_or(1.0);
                (min, max, Some(attr_number(element, "value").unwrap_or(min)))
            };
            let fill_colour = if kind == "meter" {
                Color::rgba(60, 160, 80, 255)
            } else {
                Color::rgba(60, 120, 220, 255)
            };
            if let Some(value) = value {
                let fraction = control_fraction(value, min, max);
                let width = (fraction * content_width as f64).round() as i32;
                if width > 0 {
                    out.push(Node::fill(
                        Rect::new(content_x, content_y, width, content_height),
                        fill_colour,
                    ));
                }
            }
        }
        _ => {}
    }
}

/// One laid-out element's border box, keyed by its element-index path from the
/// document root (the live DOM uses the same path; A4.3 layout-visible API).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ElementBox {
    pub path: Vec<usize>,
    pub x: i32,
    pub y: i32,
    pub width: i32,
    pub height: i32,
    /// Scrollable content width (`scrollWidth`) for a scroll container.
    pub scroll_width: i32,
    /// Scrollable content height (`scrollHeight`) for a scroll container.
    pub scroll_height: i32,
    /// CSS `pointer-events` hit-test permission; false boxes are skipped by pointer input.
    pub pointer_events: bool,
}

/// Records the border box layout actually placed for every element.
#[derive(Default)]
pub struct BoxRecorder {
    enabled: bool,
    boxes: RefCell<HashMap<usize, Rect>>,
    scopes: RefCell<Vec<Vec<(usize, Rect)>>>,
    scrolls: RefCell<HashMap<usize, (i32, i32)>>,
    transforms: RefCell<HashMap<usize, jawn_ui::Affine2D>>,
    pointer_events: RefCell<HashMap<usize, bool>>,
    /// Scene node blocks laid out for out-of-flow positioned elements, keyed
    /// by live DOM node id, so the host's SceneCache can drop a hidden layer
    /// without relaying out the whole page (job 00001001).
    positioned_blocks: RefCell<HashMap<u64, PositionedRecord>>,
}

impl BoxRecorder {
    pub fn disabled() -> BoxRecorder {
        BoxRecorder::default()
    }

    fn recording() -> BoxRecorder {
        BoxRecorder {
            enabled: true,
            boxes: RefCell::new(HashMap::new()),
            scopes: RefCell::new(Vec::new()),
            scrolls: RefCell::new(HashMap::new()),
            transforms: RefCell::new(HashMap::new()),
            pointer_events: RefCell::new(HashMap::new()),
            positioned_blocks: RefCell::new(HashMap::new()),
        }
    }
    pub fn record(&self, element: &Element, rect: Rect) {
        self.record_key(element as *const Element as usize, rect);
    }

    /// Record a box by its element pointer key (for boxes that belong to an
    /// inline element or an SVG child the layout did not walk as a box).
    pub fn record_key(&self, key: usize, rect: Rect) {
        if !self.enabled || key == 0 {
            return;
        }
        let mut scopes = self.scopes.borrow_mut();
        if let Some(scope) = scopes.last_mut() {
            scope.push((key, rect));
        } else {
            self.boxes.borrow_mut().insert(key, rect);
        }
    }

    /// Record a box for an element that can span several lines: the stored
    /// rectangle is the union of every fragment recorded for that key.
    pub fn record_union(&self, key: usize, rect: Rect) {
        if !self.enabled || key == 0 {
            return;
        }
        let merge = |existing: &Rect, rect: Rect| {
            let x0 = existing.x.min(rect.x);
            let y0 = existing.y.min(rect.y);
            let x1 = (existing.x + existing.width).max(rect.x + rect.width);
            let y1 = (existing.y + existing.height).max(rect.y + rect.height);
            Rect::new(x0, y0, x1 - x0, y1 - y0)
        };
        let mut scopes = self.scopes.borrow_mut();
        if let Some(scope) = scopes.last_mut() {
            if let Some(entry) = scope.iter_mut().find(|(k, _)| *k == key) {
                entry.1 = merge(&entry.1, rect);
            } else {
                scope.push((key, rect));
            }
        } else {
            let mut boxes = self.boxes.borrow_mut();
            match boxes.get(&key).copied() {
                Some(existing) => {
                    boxes.insert(key, merge(&existing, rect));
                }
                None => {
                    boxes.insert(key, rect);
                }
            }
        }
    }

    pub fn begin_scope(&self) {
        if self.enabled {
            self.scopes.borrow_mut().push(Vec::new());
        }
    }

    pub fn end_scope(&self) -> Vec<(usize, Rect)> {
        if !self.enabled {
            return Vec::new();
        }
        self.scopes.borrow_mut().pop().unwrap_or_default()
    }

    pub fn merge(&self, items: Vec<(usize, Rect)>) {
        if !self.enabled {
            return;
        }
        let mut scopes = self.scopes.borrow_mut();
        if let Some(scope) = scopes.last_mut() {
            scope.extend(items);
        } else {
            let mut boxes = self.boxes.borrow_mut();
            for (key, rect) in items {
                boxes.insert(key, rect);
            }
        }
    }

    pub fn record_transform(&self, element: &Element, transform: jawn_ui::Affine2D) {
        if !self.enabled {
            return;
        }
        let key = element as *const Element as usize;
        self.transforms.borrow_mut().insert(key, transform);
    }

    pub fn finish_transforms(&self) -> HashMap<usize, jawn_ui::Affine2D> {
        self.transforms.borrow().clone()
    }

    pub fn merge_shifted(&self, items: Vec<(usize, Rect)>, dx: i32, dy: i32) -> Vec<(usize, Rect)> {
        if !self.enabled || items.is_empty() {
            return items;
        }
        {
            let mut transforms = self.transforms.borrow_mut();
            for (key, _) in &items {
                if let Some(transform) = transforms.get_mut(key) {
                    *transform = transform.conjugated_shift(dx, dy);
                }
            }
        }
        let shifted: Vec<(usize, Rect)> = items
            .into_iter()
            .map(|(key, rect)| {
                (
                    key,
                    Rect::new(rect.x + dx, rect.y + dy, rect.width, rect.height),
                )
            })
            .collect();
        self.merge(shifted.clone());
        shifted
    }

    pub fn finish(&self) -> HashMap<usize, Rect> {
        self.boxes.borrow().clone()
    }

    pub fn record_scroll(&self, element: &Element, width: i32, height: i32) {
        if !self.enabled {
            return;
        }
        let key = element as *const Element as usize;
        self.scrolls
            .borrow_mut()
            .insert(key, (width.max(0), height.max(0)));
    }

    pub fn finish_scrolls(&self) -> HashMap<usize, (i32, i32)> {
        self.scrolls.borrow().clone()
    }

    pub fn record_pointer_events(&self, element: &Element, enabled: bool) {
        if !self.enabled {
            return;
        }
        let key = element as *const Element as usize;
        self.pointer_events.borrow_mut().insert(key, enabled);
    }

    pub fn finish_pointer_events(&self) -> HashMap<usize, bool> {
        self.pointer_events.borrow().clone()
    }

    pub fn transform_for(&self, key: usize) -> Option<jawn_ui::Affine2D> {
        self.transforms.borrow().get(&key).copied()
    }

    pub fn scroll_for(&self, key: usize) -> Option<(i32, i32)> {
        self.scrolls.borrow().get(&key).copied()
    }

    pub fn pointer_events_for(&self, key: usize) -> Option<bool> {
        self.pointer_events.borrow().get(&key).copied()
    }

    /// Remember the paints laid out for an out-of-flow positioned element so a
    /// later hide can drop them from the cached scene without a full relayout
    /// (job 00001001).
    pub fn record_positioned_block(
        &self,
        dom_node: u64,
        z_index: i32,
        containing: (i32, i32, i32, Option<i32>),
        owner: u64,
        nodes: &[Node],
    ) {
        if !self.enabled || dom_node == 0 || nodes.is_empty() {
            return;
        }
        self.positioned_blocks.borrow_mut().insert(
            dom_node,
            PositionedRecord {
                z_index,
                containing,
                owner,
                nodes: nodes.to_vec(),
            },
        );
    }

    /// The positioned-block records whose live DOM node id is in `dom_nodes`
    /// (job 00001038 in-flow child cache).
    pub fn positioned_records_for(
        &self,
        dom_nodes: &std::collections::HashSet<u64>,
    ) -> Vec<(u64, PositionedRecord)> {
        self.positioned_blocks
            .borrow()
            .iter()
            .filter(|(dom_node, _)| dom_nodes.contains(dom_node))
            .map(|(dom_node, record)| (*dom_node, record.clone()))
            .collect()
    }

    pub fn finish_positioned_blocks(&self) -> HashMap<u64, PositionedRecord> {
        self.positioned_blocks.borrow().clone()
    }
}

fn collect_element_paths(
    nodes: &[HtmlNode],
    path: &mut Vec<usize>,
    out: &mut HashMap<usize, Vec<usize>>,
) {
    let mut index = 0usize;
    for node in nodes {
        if let HtmlNode::Element(element) = node {
            path.push(index);
            out.insert(element as *const Element as usize, path.clone());
            collect_element_paths(&element.children, path, out);
            path.pop();
            index += 1;
        }
    }
}

/// Lay out the document and return the border box placed for each element,
/// keyed by its element-index path from the document root.
pub fn layout_element_boxes(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
) -> Vec<ElementBox> {
    layout_element_boxes_with_animations(document, stylesheet, width, height, None)
}

/// Like [`layout_element_boxes`], with running CSS animation overrides so
/// `getBoundingClientRect`/`elementsFromPoint` follow a transform animation.
pub fn layout_element_boxes_with_animations(
    document: &Document,
    stylesheet: &StyleSheet,
    width: i32,
    height: i32,
    animations: Option<&AnimationOverrides>,
) -> Vec<ElementBox> {
    let width = width.max(1);
    let height = height.max(1);
    let filtered = stylesheet.for_viewport(width, height);
    layout_element_boxes_with_filtered_animations(document, &filtered, width, height, animations)
}

/// Like [`layout_element_boxes_with_animations`], for a stylesheet already
/// filtered for the viewport.
pub fn layout_element_boxes_with_filtered_animations(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    animations: Option<&AnimationOverrides>,
) -> Vec<ElementBox> {
    layout_element_boxes_with_filtered_animations_and_style_cache(
        document,
        filtered,
        width,
        height,
        animations,
        None,
    )
}

/// Like [`layout_element_boxes_with_filtered_animations`], with a shared style
/// cache.
pub fn layout_element_boxes_with_filtered_animations_and_style_cache(
    document: &Document,
    filtered: &StyleSheet,
    width: i32,
    height: i32,
    animations: Option<&AnimationOverrides>,
    style_cache: Option<&std::sync::Mutex<StyleCache>>,
) -> Vec<ElementBox> {
    let width = width.max(1);
    let height = height.max(1);
    let recorder = BoxRecorder::recording();
    let mut layout = Layout {
        sheet: filtered,
        style_cache,
        floats: RefCell::new(FloatContext::new()),
        pending_marker: None,
        positioned: None,
        parent_height: None,
        recorder,
        canvases: None,
        canvas_slots: None,
        images: None,
        viewport: (width, height),
        animations,
        incremental: None,
    };
    let mut nodes = Vec::new();
    let root_style = ComputedStyle::initial();
    layout.layout_children(
        &document.children,
        0,
        0,
        width,
        &[],
        &root_style,
        None,
        None,
        &mut nodes,
    );
    let boxes = finish_element_boxes(&layout.recorder, document);
    boxes
}

fn finish_element_boxes(recorder: &BoxRecorder, document: &Document) -> Vec<ElementBox> {
    let mut paths: HashMap<usize, Vec<usize>> = HashMap::new();
    collect_element_paths(&document.children, &mut Vec::new(), &mut paths);
    let boxes = recorder.finish();
    let scrolls = recorder.finish_scrolls();
    let transforms = recorder.finish_transforms();
    let pointer_events = recorder.finish_pointer_events();
    let mut parents: HashMap<usize, Option<usize>> = HashMap::new();
    collect_element_parents(&document.children, None, &mut parents);
    let mut memo: HashMap<usize, jawn_ui::Affine2D> = HashMap::new();
    let mut out = Vec::new();
    for (pointer, rect) in boxes {
        if let Some(path) = paths.get(&pointer) {
            let accumulated = accumulated_transform(pointer, &transforms, &parents, &mut memo);
            let rect = if accumulated.is_identity() {
                rect
            } else {
                accumulated.map_rect(rect)
            };
            let (scroll_width, scroll_height) = scrolls
                .get(&pointer)
                .copied()
                .unwrap_or((rect.width, rect.height));
            out.push(ElementBox {
                path: path.clone(),
                x: rect.x,
                y: rect.y,
                width: rect.width,
                height: rect.height,
                scroll_width,
                scroll_height,
                pointer_events: pointer_events.get(&pointer).copied().unwrap_or(true),
            });
        }
    }
    out.sort_by(|a, b| a.path.cmp(&b.path));
    out
}

fn collect_element_parents(
    nodes: &[HtmlNode],
    parent: Option<usize>,
    out: &mut HashMap<usize, Option<usize>>,
) {
    for node in nodes {
        if let HtmlNode::Element(element) = node {
            let key = element as *const Element as usize;
            out.insert(key, parent);
            collect_element_parents(&element.children, Some(key), out);
        }
    }
}

fn accumulated_transform(
    key: usize,
    transforms: &HashMap<usize, jawn_ui::Affine2D>,
    parents: &HashMap<usize, Option<usize>>,
    memo: &mut HashMap<usize, jawn_ui::Affine2D>,
) -> jawn_ui::Affine2D {
    if let Some(value) = memo.get(&key) {
        return *value;
    }
    let own = transforms
        .get(&key)
        .copied()
        .unwrap_or(jawn_ui::Affine2D::IDENTITY);
    let value = match parents.get(&key).copied().flatten() {
        Some(parent) => {
            accumulated_transform(parent, transforms, parents, memo).multiply(own)
        }
        None => own,
    };
    memo.insert(key, value);
    value
}

/// Cross-frame computed-style cache shared by the scene, layout and box-query
/// paths. `key` is `(dom style revision, stylesheet generation, width, height)`;
/// `prepare` clears the map when that key changes.
#[derive(Default)]
pub struct StyleCache {
    pub key: Option<(u64, u64, i32, i32)>,
    pub styles: HashMap<u64, ComputedStyle>,
    /// Resolved `::before` / `::after` styles keyed by `(dom_node, slot)`
    /// (`1` before, `2` after; job 00001357).
    pub pseudo: HashMap<(u64, u8), ComputedStyle>,
    /// DOM revision and pending-mutation count at the last prepare, so an
    /// inert attribute write can advance the key without clearing the entries
    /// (job 00001393).
    pub revision: Option<u64>,
    pub mutation_mark: usize,
    /// Lookups served from the map (diagnostics/tests).
    pub hits: u64,
    /// Lookups that had to run the CSS cascade (diagnostics/tests).
    pub misses: u64,
    /// Microseconds spent running the CSS cascade on cache misses
    /// (diagnostics/tests; job 00000981).
    pub miss_us: u64,
}

impl StyleCache {
    pub fn prepare(&mut self, key: (u64, u64, i32, i32)) {
        if self.key != Some(key) {
            self.key = Some(key);
            self.styles.clear();
            self.pseudo.clear();
        }
        self.revision = None;
        self.mutation_mark = 0;
    }

    /// Advance to `key`, keeping the cached entries when `keep` is true (the
    /// mutations that moved the DOM style revision cannot change any computed
    /// style); otherwise clear them like [`Self::prepare`] (job 00001393).
    pub fn prepare_scoped(
        &mut self,
        key: (u64, u64, i32, i32),
        keep: bool,
        revision: u64,
        mutation_mark: usize,
    ) {
        if self.key != Some(key) && !keep {
            self.styles.clear();
            self.pseudo.clear();
        }
        self.key = Some(key);
        self.revision = Some(revision);
        self.mutation_mark = mutation_mark;
    }

    /// Drop the cached computed styles for the nodes `keep` returns false for,
    /// leaving every other entry in place: a class toggle can only restyle the
    /// toggled element's subtree and its following siblings' subtrees, so the
    /// rest of the document keeps its cascade result (job 00001410).
    pub fn retain_nodes(&mut self, keep: impl Fn(u64) -> bool) {
        self.styles.retain(|node, _| keep(*node));
        self.pseudo.retain(|(node, _), _| keep(*node));
    }
}

/// Tiny FNV-1a 64-bit hasher: the derived `Hash` writes for `ComputedStyle`
/// run many times faster through it than through SipHash in debug builds (job
/// 00001393). Not a security hash - only for same-process style comparison.
struct FastHasher(u64);

impl FastHasher {
    fn new(basis: u64) -> FastHasher {
        FastHasher(basis)
    }
}

impl std::hash::Hasher for FastHasher {
    fn write(&mut self, bytes: &[u8]) {
        let mut hash = self.0;
        for byte in bytes {
            hash ^= *byte as u64;
            hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
        }
        self.0 = hash;
    }

    fn finish(&self) -> u64 {
        self.0
    }
}

/// Two-lane 128-bit digest of a subtree's computed styles for the incremental
/// in-flow reuse guard (job 00001393). Each lane is an independent FNV-1a
/// basis, so a false match needs two independent 64-bit collisions.
struct StyleDigest {
    lo: FastHasher,
    hi: FastHasher,
}

impl Default for StyleDigest {
    fn default() -> Self {
        StyleDigest {
            lo: FastHasher::new(0xcbf2_9ce4_8422_2325),
            hi: FastHasher::new(0x8422_2325_cbf2_9ce4),
        }
    }
}

impl StyleDigest {
    fn node(&mut self, dom_node: u64, slot: u8, style: &ComputedStyle) {
        use std::hash::Hash;
        dom_node.hash(&mut self.lo);
        slot.hash(&mut self.lo);
        style.hash(&mut self.lo);
        dom_node.hash(&mut self.hi);
        0xa5u8.hash(&mut self.hi);
        slot.hash(&mut self.hi);
        style.hash(&mut self.hi);
    }

    fn finish(self) -> u128 {
        use std::hash::Hasher;
        ((self.lo.finish() as u128) << 64) | self.hi.finish() as u128
    }
}

struct Layout<'a> {
    sheet: &'a StyleSheet,
    /// Optional shared computed-style cache (keyed by `element.dom_node`).
    style_cache: Option<&'a std::sync::Mutex<StyleCache>>,
    /// Floats active in normal flow, in absolute scene coordinates.
    floats: RefCell<FloatContext>,
    /// Marker text for the next list item laid out.
    pending_marker: Option<String>,
    /// Nearest positioned ancestor's content box for absolute descendants.
    positioned: Option<PositionedBlock>,
    /// Definite content height of the parent block being laid out, for a
    /// child's percentage/calc height (a static parent counts too, job 00000495).
    parent_height: Option<i32>,
    recorder: BoxRecorder,
    /// Page canvas hub for `<canvas data-jawn-canvas="N">` elements.
    canvases: Option<&'a CanvasHub>,
    /// Where each painted canvas node landed, for retained canvas-only frames.
    canvas_slots: Option<&'a mut Vec<CanvasPlacement>>,
    /// Decoded page images (same-origin `<img src>` and CSS `url(...)`).
    images: Option<&'a ImageCache>,
    /// The viewport size, so `position: fixed` boxes anchor to it rather than
    /// to the body's content origin.
    viewport: (i32, i32),
    /// Running CSS animation overrides (transform/opacity) by DOM node id.
    animations: Option<&'a AnimationOverrides>,
    /// Optional incremental in-flow relayout context (job 00001038).
    incremental: Option<IncrementalCtx<'a>>,
}

impl<'a> Layout<'a> {
    /// The decoded image for an `<img src>` or CSS `url(...)`: a page URL comes
    /// from the Page image cache (fetched with WebP sidecar negotiation); a
    /// data URL decodes inline when no cache supplied it.
    fn image_for_src(&self, src: &str) -> Option<Arc<ImageData>> {
        if let Some(images) = self.images {
            if let Some(image) = images.get(src) {
                return Some(image);
            }
        }
        crate::image_decode::decode_data_url(src).ok().map(Arc::new)
    }
}

/// The content box of the nearest positioned ancestor (`position: relative` or
/// `absolute`), which is the containing block for absolute descendants.
#[derive(Clone, Copy, Debug)]
struct PositionedBlock {
    x: i32,
    y: i32,
    width: i32,
    height: Option<i32>,
    /// Live DOM node id of the positioned element that owns this block.
    owner: u64,
}

/// One floated box in absolute scene coordinates.
#[derive(Clone, Copy, Debug)]
struct FloatBox {
    side: FloatSide,
    x: i32,
    y: i32,
    width: i32,
    height: i32,
}

/// Floats active in normal flow. Blocks ignore them while inline lines and
/// `clear`ed boxes avoid them.
#[derive(Default)]
struct FloatContext {
    boxes: Vec<FloatBox>,
}

impl FloatContext {
    fn is_empty(&self) -> bool {
        self.boxes.is_empty()
    }
}

impl FloatContext {
    fn new() -> FloatContext {
        FloatContext::default()
    }

    /// Lowest y a box with `clear` must start at, given the current `y`.
    fn clear_y(&self, clear: Clear, y: i32) -> i32 {
        let mut out = y;
        for f in &self.boxes {
            let hits = matches!(clear, Clear::Both)
                || (clear == Clear::Left && f.side == FloatSide::Left)
                || (clear == Clear::Right && f.side == FloatSide::Right);
            if hits {
                out = out.max(f.y + f.height);
            }
        }
        out
    }

    fn overlaps(f: &FloatBox, y: i32, height: i32) -> bool {
        f.y < y + height && f.y + f.height > y
    }

    /// Left and right insets inside [x, x + width] for a line on [y, y + height].
    fn insets_at(&self, x: i32, width: i32, y: i32, height: i32) -> (i32, i32) {
        let mut left = 0;
        let mut right = 0;
        for f in &self.boxes {
            if !Self::overlaps(f, y, height) {
                continue;
            }
            if f.side == FloatSide::Left {
                let inset = (f.x + f.width - x).clamp(0, width);
                left = left.max(inset);
            } else if f.side == FloatSide::Right {
                let inset = (x + width - f.x).clamp(0, width);
                right = right.max(inset);
            }
        }
        (left, right)
    }

    /// The usable line region at or below `y`: left inset, remaining width and
    /// the y the line must move to when no width is left beside the floats.
    fn free_region(&self, x: i32, width: i32, mut y: i32, height: i32) -> (i32, i32, i32) {
        for _ in 0..64 {
            let (left, right) = self.insets_at(x, width, y, height);
            if left + right < width || self.boxes.is_empty() {
                return (left, (width - left - right).max(1), y);
            }
            let mut bottom = y;
            for f in &self.boxes {
                if Self::overlaps(f, y, height) {
                    bottom = bottom.max(f.y + f.height);
                }
            }
            if bottom <= y {
                break;
            }
            y = bottom;
        }
        let (left, right) = self.insets_at(x, width, y, height);
        (left, (width - left - right).max(1), y)
    }

    /// Place a float at or below `y` inside [cx, cx + cw] and return (x, y).
    fn place(
        &mut self,
        side: FloatSide,
        y: i32,
        width: i32,
        height: i32,
        cx: i32,
        cw: i32,
    ) -> (i32, i32) {
        let width = width.min(cw.max(1));
        let height = height.max(1);
        let mut y = y;
        for _ in 0..64 {
            let mut x = if side == FloatSide::Left {
                cx
            } else {
                cx + cw - width
            };
            let mut below: Option<i32> = None;
            for f in &self.boxes {
                if !Self::overlaps(f, y, height) {
                    continue;
                }
                if side == FloatSide::Left {
                    if f.side == FloatSide::Left {
                        x = x.max(f.x + f.width);
                    } else if x + width > f.x {
                        below = Some(below.map_or(f.y + f.height, |b| b.max(f.y + f.height)));
                    }
                } else if f.side == FloatSide::Right {
                    x = x.min(f.x - width);
                } else if x < f.x + f.width {
                    below = Some(below.map_or(f.y + f.height, |b| b.max(f.y + f.height)));
                }
            }
            if x < cx || x + width > cx + cw {
                let mut bottom = y;
                for f in &self.boxes {
                    if Self::overlaps(f, y, height) {
                        bottom = bottom.max(f.y + f.height);
                    }
                }
                if bottom > y {
                    y = bottom;
                    continue;
                }
            }
            if let Some(next) = below {
                y = next;
                continue;
            }
            self.boxes.push(FloatBox { side, x, y, width, height });
            return (x, y);
        }
        let x = if side == FloatSide::Left {
            cx
        } else {
            (cx + cw - width).max(cx)
        };
        self.boxes.push(FloatBox { side, x, y, width, height });
        (x, y)
    }
}

/// Resolve a declared length against the containing block's content width.
/// Resolved `line-height` in pixels for one style; `0` means the natural
/// glyph line box.
fn line_height_px(style: &ComputedStyle) -> i32 {
    match style.line_height {
        LineHeight::Normal => 0,
        LineHeight::Px(px) => px.max(0),
        LineHeight::Factor(factor) => {
            let base = style.font_scale.max(1) * GLYPH_HEIGHT;
            (base * factor + 50) / 100
        }
    }
}

fn resolve_linear(linear: LinearLength, basis: i32) -> i64 {
    linear.px as i64
        + (((basis as i64) * (linear.percent as i64)) / 100)
        + ((linear.em as i64 * 7) / 100)
        + ((linear.rem as i64 * 7) / 100)
}

/// A 2D affine matrix in pixel units: `x' = a*x + c*y + e`, `y' = b*x + d*y + f`.
#[derive(Clone, Copy)]
struct Affine2D {
    a: f64,
    b: f64,
    c: f64,
    d: f64,
    e: f64,
    f: f64,
}

impl Affine2D {
    fn identity() -> Affine2D {
        Affine2D {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            e: 0.0,
            f: 0.0,
        }
    }

    fn translate(x: f64, y: f64) -> Affine2D {
        Affine2D {
            a: 1.0,
            b: 0.0,
            c: 0.0,
            d: 1.0,
            e: x,
            f: y,
        }
    }

    fn scale(x: f64, y: f64) -> Affine2D {
        Affine2D {
            a: x,
            b: 0.0,
            c: 0.0,
            d: y,
            e: 0.0,
            f: 0.0,
        }
    }

    fn rotate(deg: f64) -> Affine2D {
        let radians = deg.to_radians();
        let (sin, cos) = (radians.sin(), radians.cos());
        Affine2D {
            a: cos,
            b: sin,
            c: -sin,
            d: cos,
            e: 0.0,
            f: 0.0,
        }
    }

    /// Matrix product `self * other`: `other` applies first, then `self`.
    fn multiply(self, other: Affine2D) -> Affine2D {
        Affine2D {
            a: self.a * other.a + self.c * other.b,
            b: self.b * other.a + self.d * other.b,
            c: self.a * other.c + self.c * other.d,
            d: self.b * other.c + self.d * other.d,
            e: self.a * other.e + self.c * other.f + self.e,
            f: self.b * other.e + self.d * other.f + self.f,
        }
    }

    fn apply(&self, x: f64, y: f64) -> (f64, f64) {
        (
            self.a * x + self.c * y + self.e,
            self.b * x + self.d * y + self.f,
        )
    }

    fn invert(&self) -> Option<Affine2D> {
        let det = self.a * self.d - self.b * self.c;
        if det.abs() < 1e-9 {
            return None;
        }
        let ia = self.d / det;
        let ib = -self.b / det;
        let ic = -self.c / det;
        let id = self.a / det;
        Some(Affine2D {
            a: ia,
            b: ib,
            c: ic,
            d: id,
            e: -(ia * self.e + ic * self.f),
            f: -(ib * self.e + id * self.f),
        })
    }

    /// Build the element matrix from its transform list, wrapped around the
    /// `transform-origin` point `(ox, oy)`.
    fn from_transform(list: TransformList, ox: f64, oy: f64) -> Affine2D {
        let mut matrix = Affine2D::identity();
        for op in list.ops() {
            let next = match *op {
                TransformOp::Translate { x, y } => {
                    Affine2D::translate(x as f64 / 1000.0, y as f64 / 1000.0)
                }
                TransformOp::Scale { x, y } => {
                    Affine2D::scale(x as f64 / 1000.0, y as f64 / 1000.0)
                }
                TransformOp::Rotate(deg) => Affine2D::rotate(deg as f64 / 1000.0),
            };
            matrix = matrix.multiply(next);
        }
        Affine2D::translate(ox, oy)
            .multiply(matrix)
            .multiply(Affine2D::translate(-ox, -oy))
    }

    /// Convert to the scene's fixed-point affine (`jawn-ui`).
    fn to_ui(&self) -> jawn_ui::Affine2D {
        let milli = |value: f64| -> i32 { (value * 1000.0).round() as i32 };
        jawn_ui::Affine2D {
            a: milli(self.a),
            b: milli(self.b),
            c: milli(self.c),
            d: milli(self.d),
            e: milli(self.e),
            f: milli(self.f),
        }
    }
}

/// Apply an element's opacity and `transform` to the nodes it laid out.
///
/// Translation-only lists shift the nodes in place. Scale and rotation keep
/// the real scene nodes and attach the affine transform to each (the scene
/// paints them transformed and hit-tests by the inverse), so actions, clips
/// and geometry metadata survive; the applied matrix is returned so the
/// recorder can map the element's box for `getBoundingClientRect`/
/// `elementsFromPoint`.
fn apply_element_paint(
    style: &ComputedStyle,
    box_rect: Rect,
    nodes: &mut [Node],
) -> Option<jawn_ui::Affine2D> {
    let opacity = style.opacity.clamp(0, 100);
    let apply_opacity = |nodes: &mut [Node]| {
        if opacity < 100 {
            for node in nodes.iter_mut() {
                node.color.a = ((node.color.a as i32 * opacity) / 100) as u8;
            }
        }
    };
    let list = style.transform;
    if list.is_identity() {
        apply_opacity(nodes);
        return None;
    }
    if list.is_translation_only() {
        let mut total_x = 0i64;
        let mut total_y = 0i64;
        for op in list.ops() {
            if let TransformOp::Translate { x, y } = op {
                total_x += *x as i64;
                total_y += *y as i64;
            }
        }
        let dx = (total_x / 1000) as i32;
        let dy = (total_y / 1000) as i32;
        if dx != 0 || dy != 0 {
            for node in nodes.iter_mut() {
                shift_node(node, dx, dy);
            }
        }
        apply_opacity(nodes);
        return if dx != 0 || dy != 0 {
            Some(jawn_ui::Affine2D::translate(dx, dy))
        } else {
            None
        };
    }
    let (ox_len, oy_len) = style.transform_origin;
    let ox = box_rect.x + resolve_length(ox_len, box_rect.width.max(1));
    let oy = box_rect.y + resolve_length(oy_len, box_rect.height.max(1));
    let matrix = Affine2D::from_transform(list, ox as f64, oy as f64).to_ui();
    for node in nodes.iter_mut() {
        node.transform = Some(match node.transform {
            Some(existing) => matrix.multiply(existing),
            None => matrix,
        });
    }
    apply_opacity(nodes);
    Some(matrix)
}

/// Shift one laid-out node by `(dx, dy)` in output pixels, keeping any affine
/// transform conjugated so the painted result moves with the box.
fn shift_node(node: &mut Node, dx: i32, dy: i32) {
    if dx == 0 && dy == 0 {
        return;
    }
    let bounds = node.bounds;
    node.bounds = Rect::new(bounds.x + dx, bounds.y + dy, bounds.width, bounds.height);
    if let Some(clip) = node.clip {
        node.clip = Some(Rect::new(
            clip.x + dx,
            clip.y + dy,
            clip.width,
            clip.height,
        ));
    }
    if let Some(transform) = node.transform {
        node.transform = Some(transform.conjugated_shift(dx, dy));
    }
}

fn resolve_length(length: Length, basis: i32) -> i32 {
    resolve_length_raw(length, basis).max(0).min(i32::MAX as i64) as i32
}

/// Like `resolve_length` but keeps a negative result: inset offsets (`top`,
/// `right`, `bottom`, `left`) and transforms use negative values (the dock's
/// `bottom: -77px` tuck).
pub fn resolve_offset_length(length: Length, basis: i32) -> i32 {
    resolve_length_raw(length, basis)
        .clamp(i32::MIN as i64, i32::MAX as i64) as i32
}

fn resolve_length_raw(length: Length, basis: i32) -> i64 {
    match length {
        Length::Px(px) => px as i64,
        Length::Percent(pct) => (((basis as i64) * (pct as i64)) / 100),
        Length::Calc { px, percent } => px as i64 + (((basis as i64) * (percent as i64)) / 100),
        Length::CalcEm { px, percent, em, rem } => {
            px as i64
                + (((basis as i64) * (percent as i64)) / 100)
                + ((em as i64 * 7) / 100)
                + ((rem as i64 * 7) / 100)
        }
        Length::Em(value) | Length::Rem(value) => (value as i64 * 7) / 100,
        Length::Min(a, b) => resolve_linear(a, basis).min(resolve_linear(b, basis)),
        Length::Max(a, b) => resolve_linear(a, basis).max(resolve_linear(b, basis)),
        Length::Clamp(low, value, high) => {
            resolve_linear(value, basis).max(resolve_linear(low, basis)).min(resolve_linear(high, basis))
        }
    }
}

/// Resolve margin/padding sides declared in pixels or as a percentage of
/// `basis` (the containing block's content width).
fn resolve_edges(px: Edges, percent: Edges, basis: i32) -> Edges {
    let side = |px: i32, percent: i32| px + (((basis as i64) * (percent as i64)) / 100) as i32;
    Edges {
        top: side(px.top, percent.top),
        right: side(px.right, percent.right),
        bottom: side(px.bottom, percent.bottom),
        left: side(px.left, percent.left),
    }
}

/// Margins + borders + padding on the horizontal axis.
fn outer_horizontal(style: &ComputedStyle, basis: i32) -> i32 {
    let margin = resolve_edges(style.margin, style.margin_percent, basis);
    let padding = resolve_edges(style.padding, style.padding_percent, basis);
    margin.left
        + margin.right
        + style.border.left
        + style.border.right
        + padding.left
        + padding.right
}

/// Margins + borders + padding on the vertical axis.
fn outer_vertical(style: &ComputedStyle, basis: i32) -> i32 {
    let margin = resolve_edges(style.margin, style.margin_percent, basis);
    let padding = resolve_edges(style.padding, style.padding_percent, basis);
    margin.top
        + margin.bottom
        + style.border.top
        + style.border.bottom
        + padding.top
        + padding.bottom
}

/// The width of a text node with its whitespace collapsed, measured through
/// the `TextEngine` seam.
fn collapsed_text_width(text: &str, scale: i32, family: &str) -> i32 {
    let engine = text::engine_for(family);
    let collapsed = engine.collapse(text);
    if collapsed.is_empty() {
        return 0;
    }
    engine.width(&collapsed, scale)
}

/// Offset before the first item and extra space between items for
/// `justify-content`, given the remaining free main-axis space.
fn justify_offsets(justify: JustifyContent, free: i32, count: usize) -> (i32, i32) {
    if free <= 0 || count == 0 {
        return (0, 0);
    }
    match justify {
        JustifyContent::FlexStart => (0, 0),
        JustifyContent::FlexEnd => (free, 0),
        JustifyContent::Center => (free / 2, 0),
        JustifyContent::SpaceBetween => {
            if count > 1 {
                (0, free / (count as i32 - 1))
            } else {
                (0, 0)
            }
        }
        JustifyContent::SpaceAround => {
            let slot = free / count as i32;
            (slot / 2, slot)
        }
        JustifyContent::SpaceEvenly => {
            let slot = free / (count as i32 + 1);
            (slot, slot)
        }
    }
}

/// One flex/grid item: its source node plus its computed style (text nodes
/// use an anonymous inline style inheriting from their parent). The source
/// carries the ancestor chain above an element item so `display:contents`
/// wrappers have already been promoted away at collection time (job
/// 00000635): wrappers contribute their children as items, with the wrapper
/// itself in the chain for descendant matching and inheritance.
enum FlexSource<'a> {
    Text(&'a str),
    Element(&'a Element, Vec<&'a Element>),
}

struct FlexItem<'a> {
    source: FlexSource<'a>,
    style: ComputedStyle,
}

impl<'a> FlexItem<'a> {
    fn is_element(&self) -> bool {
        matches!(self.source, FlexSource::Element(..))
    }

    /// Ancestor chain for laying out this item's element: the chain above it
    /// (including any contents wrappers) plus the element itself.
    fn ancestors_with(&self, element: &'a Element) -> Vec<&'a Element> {
        match &self.source {
            FlexSource::Element(_, chain) => {
                let mut next = chain.clone();
                next.push(element);
                next
            }
            FlexSource::Text(_) => vec![element],
        }
    }
}

/// One grid item's resolved cell placement (0-based column/row and spans).
#[derive(Clone, Copy)]
struct GridCell {
    column: usize,
    row: usize,
    column_span: usize,
    row_span: usize,
}

/// Resolve a CSS grid line (1-based; negative counts from the end) to a 0-based
/// line index.
fn resolve_grid_line(line: i32, tracks: usize) -> usize {
    if line > 0 {
        (line - 1).max(0) as usize
    } else {
        (tracks as i32 + line + 1).max(0) as usize
    }
}

/// Resolve a grid placement's start/end lines or spans against `tracks` into a
/// 0-based start column/row (when explicit) and a span of at least one.
fn resolve_grid_placement(start: GridLine, end: GridLine, tracks: usize) -> (Option<usize>, usize) {
    match (start, end) {
        (GridLine::Line(s), GridLine::Line(e)) => {
            let s = resolve_grid_line(s, tracks);
            let e = resolve_grid_line(e, tracks);
            (Some(s), e.saturating_sub(s).max(1))
        }
        (GridLine::Line(s), GridLine::Span(span)) => {
            (Some(resolve_grid_line(s, tracks)), span.max(1) as usize)
        }
        (GridLine::Line(s), GridLine::Auto) => (Some(resolve_grid_line(s, tracks)), 1),
        (GridLine::Span(span), _) => (None, span.max(1) as usize),
        (GridLine::Auto, GridLine::Line(e)) => {
            let e = resolve_grid_line(e, tracks);
            (Some(e.saturating_sub(1)), 1)
        }
        (GridLine::Auto, GridLine::Span(span)) => (None, span.max(1) as usize),
        (GridLine::Auto, GridLine::Auto) => (None, 1),
    }
}

fn ensure_grid_cells(occupied: &mut Vec<Vec<bool>>, rows: usize, cols: usize) {
    while occupied.len() < rows {
        occupied.push(Vec::new());
    }
    for row in occupied.iter_mut() {
        if row.len() < cols {
            row.resize(cols, false);
        }
    }
}

fn grid_area_free(
    occupied: &[Vec<bool>],
    row: usize,
    col: usize,
    row_span: usize,
    col_span: usize,
) -> bool {
    for r in row..row + row_span {
        let Some(row_cells) = occupied.get(r) else {
            continue;
        };
        for c in col..col + col_span {
            if row_cells.get(c).copied().unwrap_or(false) {
                return false;
            }
        }
    }
    true
}

fn mark_grid_area(
    occupied: &mut Vec<Vec<bool>>,
    row: usize,
    col: usize,
    row_span: usize,
    col_span: usize,
) {
    ensure_grid_cells(occupied, row + row_span, col + col_span);
    for r in row..row + row_span {
        for c in col..col + col_span {
            occupied[r][c] = true;
        }
    }
}

/// Place grid items into cells: named `grid-area` items first, then explicit
/// lines and spans, then row-major auto-placement from the cursor, growing
/// implicit columns and rows as needed.
fn place_grid_items(
    items: &[FlexItem<'_>],
    base_columns: usize,
    base_rows: usize,
    areas: &GridAreas,
    flow: GridAutoFlow,
) -> (Vec<GridCell>, usize) {
    let column_flow = matches!(flow, GridAutoFlow::Column | GridAutoFlow::DenseColumn);
    let dense = matches!(flow, GridAutoFlow::DenseRow | GridAutoFlow::DenseColumn);
    let mut row_limit = base_rows.max(1);
    let mut column_count = base_columns.max(1).max(areas.cols());
    let mut occupied: Vec<Vec<bool>> = Vec::new();
    let mut placements: Vec<Option<GridCell>> = vec![None; items.len()];
    for (index, item) in items.iter().enumerate() {
        if item.style.grid_area == 0 {
            continue;
        }
        let Some((row, col, row_span, col_span)) = areas.area_bounds(item.style.grid_area) else {
            continue;
        };
        let row_span = row_span.clamp(1, MAX_GRID_TRACKS);
        let col_span = col_span.clamp(1, MAX_GRID_TRACKS);
        if col + col_span > column_count {
            column_count = col + col_span;
            let rows = occupied.len();
            ensure_grid_cells(&mut occupied, rows, column_count);
        }
        mark_grid_area(&mut occupied, row, col, row_span, col_span);
        placements[index] = Some(GridCell {
            column: col,
            row,
            column_span: col_span,
            row_span,
        });
    }
    let mut cursor_row = 0usize;
    let mut cursor_col = 0usize;
    for (index, item) in items.iter().enumerate() {
        if placements[index].is_some() {
            continue;
        }
        let placement = &item.style.grid_item;
        let (start_col, raw_col_span) =
            resolve_grid_placement(placement.column_start, placement.column_end, column_count);
        let (start_row, raw_row_span) =
            resolve_grid_placement(placement.row_start, placement.row_end, 0);
        let col_span = raw_col_span.clamp(1, MAX_GRID_TRACKS);
        let row_span = raw_row_span.clamp(1, MAX_GRID_TRACKS);
        if let Some(c) = start_col {
            if c + col_span > column_count {
                column_count = c + col_span;
                let rows = occupied.len();
                ensure_grid_cells(&mut occupied, rows, column_count);
            }
        } else if col_span > column_count {
            column_count = col_span;
            let rows = occupied.len();
            ensure_grid_cells(&mut occupied, rows, column_count);
        }
        let (row, col) = match (start_row, start_col) {
            (Some(r), Some(c)) => (r, c),
            (Some(r), None) => {
                let mut c = 0usize;
                loop {
                    if c + col_span > column_count {
                        column_count = c + col_span;
                        ensure_grid_cells(&mut occupied, r + row_span, column_count);
                    }
                    if grid_area_free(&occupied, r, c, row_span, col_span) {
                        break (r, c);
                    }
                    c += 1;
                }
            }
            (None, Some(c)) => {
                let mut r = cursor_row;
                while !grid_area_free(&occupied, r, c, row_span, col_span) {
                    r += 1;
                }
                (r, c)
            }
            (None, None) => {
                if column_flow {
                    let mut r = if dense { 0 } else { cursor_row };
                    let mut c = if dense { 0 } else { cursor_col };
                    loop {
                        if r + row_span > row_limit {
                            r = 0;
                            c += 1;
                            continue;
                        }
                        if c + col_span > column_count {
                            column_count = c + col_span;
                            ensure_grid_cells(
                                &mut occupied,
                                row_limit.max(r + row_span),
                                column_count,
                            );
                        }
                        if row_limit < r + row_span {
                            row_limit = r + row_span;
                        }
                        if grid_area_free(&occupied, r, c, row_span, col_span) {
                            break (r, c);
                        }
                        r += 1;
                    }
                } else {
                    let mut r = if dense { 0 } else { cursor_row };
                    let mut c = if dense { 0 } else { cursor_col };
                    loop {
                        if c + col_span > column_count {
                            r += 1;
                            c = 0;
                            continue;
                        }
                        if grid_area_free(&occupied, r, c, row_span, col_span) {
                            break (r, c);
                        }
                        c += 1;
                    }
                }
            }
        };
        mark_grid_area(&mut occupied, row, col, row_span, col_span);
        placements[index] = Some(GridCell {
            column: col,
            row,
            column_span: col_span,
            row_span,
        });
        if column_flow {
            cursor_row = row + row_span;
            cursor_col = col;
            if cursor_row >= row_limit {
                cursor_row = 0;
                cursor_col = col + col_span;
            }
        } else {
            cursor_row = row;
            cursor_col = col + col_span;
            if cursor_col >= column_count {
                cursor_col = 0;
                cursor_row += 1;
            }
        }
    }
    let placements = placements
        .into_iter()
        .map(|cell| {
            cell.unwrap_or(GridCell {
                column: 0,
                row: 0,
                column_span: 1,
                row_span: 1,
            })
        })
        .collect();
    (placements, column_count)
}

impl<'a> Layout<'a> {
    /// Compute an element's style and apply any running CSS animation
    /// override for its DOM node.
    fn positioned_seen_for_cache(&self) -> u32 {
        self.incremental
            .as_ref()
            .map_or(0, |ctx| ctx.positioned_seen.get())
    }

    fn float_seen_for_cache(&self) -> u32 {
        self.incremental
            .as_ref()
            .map_or(0, |ctx| ctx.float_seen.get())
    }

    fn canvas_slots_len(&self) -> usize {
        match self.canvas_slots.as_ref() {
            Some(slots) => slots.len(),
            None => 0,
        }
    }

    fn style_for(
        &self,
        element: &Element,
        ancestors: &[&Element],
        parent: &ComputedStyle,
    ) -> ComputedStyle {
        let mut cached = None;
        if let Some(cache) = self.style_cache {
            if element.dom_node != 0 {
                if let Ok(mut guard) = cache.lock() {
                    if let Some(found) = guard.styles.get(&element.dom_node) {
                        cached = Some(found.clone());
                        guard.hits += 1;
                    }
                }
            }
        }
        let mut style = match cached {
            Some(style) => style,
            None => {
                let compute_start = std::time::Instant::now();
                let style = compute_style(element, ancestors, parent, self.sheet);
                let compute_us = compute_start.elapsed().as_micros() as u64;
                if let Some(cache) = self.style_cache {
                    if element.dom_node != 0 {
                        if let Ok(mut guard) = cache.lock() {
                            guard.misses += 1;
                            guard.miss_us += compute_us;
                            guard.styles.insert(element.dom_node, style.clone());
                        }
                    }
                }
                style
            }
        };
        if let Some(animations) = self.animations {
            if let Some(sample) = animations.get(element.dom_node) {
                sample.apply(&mut style);
            }
        }
        style
    }

    /// Resolve one of `element`'s `::before` / `::after` styles through the
    /// shared style cache (job 00001357: pseudo styles are part of the
    /// incremental reuse guard and are cached like element styles).
    fn pseudo_style_for(
        &self,
        element: &Element,
        ancestors: &[&Element],
        parent: &ComputedStyle,
        pseudo: PseudoElement,
    ) -> ComputedStyle {
        let slot = match pseudo {
            PseudoElement::Before => 1u8,
            PseudoElement::After => 2u8,
        };
        if let Some(cache) = self.style_cache {
            if element.dom_node != 0 {
                if let Ok(guard) = cache.lock() {
                    if let Some(found) = guard.pseudo.get(&(element.dom_node, slot)) {
                        return *found;
                    }
                }
            }
        }
        let style = compute_pseudo_style(element, ancestors, parent, self.sheet, pseudo);
        if let Some(cache) = self.style_cache {
            if element.dom_node != 0 {
                if let Ok(mut guard) = cache.lock() {
                    guard.pseudo.insert((element.dom_node, slot), style);
                }
            }
        }
        style
    }

    /// A 128-bit digest of the computed styles (element and `::before`/`::after`)
    /// of `element` and its whole subtree (job 00001357, compact digest from job
    /// 00001393). One ancestor-path buffer is reused for the whole walk.
    fn subtree_style_digest<'e>(
        &self,
        element: &'e Element,
        ancestors: &[&'e Element],
        style: &ComputedStyle,
    ) -> u128 {
        let pseudo_rules = self
            .incremental
            .as_ref()
            .is_some_and(|ctx| ctx.pseudo_rules);
        let mut path: Vec<&'e Element> = Vec::with_capacity(ancestors.len() + 8);
        path.extend_from_slice(ancestors);
        let mut digest = StyleDigest::default();
        self.hash_subtree_styles(element, &mut path, style, pseudo_rules, &mut digest);
        digest.finish()
    }

    fn hash_subtree_styles<'e>(
        &self,
        element: &'e Element,
        path: &mut Vec<&'e Element>,
        style: &ComputedStyle,
        pseudo_rules: bool,
        digest: &mut StyleDigest,
    ) {
        digest.node(element.dom_node, 0, style);
        if pseudo_rules {
            let before = self.pseudo_style_for(element, path, style, PseudoElement::Before);
            digest.node(element.dom_node, 1, &before);
            let after = self.pseudo_style_for(element, path, style, PseudoElement::After);
            digest.node(element.dom_node, 2, &after);
        }
        path.push(element);
        for child in &element.children {
            if let HtmlNode::Element(child) = child {
                let child_style = self.style_for(child, path, style);
                self.hash_subtree_styles(child, path, &child_style, pseudo_rules, digest);
            }
        }
        path.pop();
    }

    /// Record the box of an empty inline element sitting in a whitespace-only
    /// run: no line box is created for it, so the box sits at the run's start
    /// (job 00001449).
    fn record_spacer_only(
        &self,
        items: &[InlineItem],
        spans: &[InlineSpan],
        x: i32,
        y: i32,
        _width: i32,
        _align: TextAlign,
    ) {
        for item in items {
            if let InlineItem::Spacer(span) = item {
                if let Some(inline) = spans.get(*span) {
                    self.recorder.record_union(
                        inline.key,
                        Rect::new(x, y, 0, inline.line_height.max(1)),
                    );
                }
            }
        }
    }

    fn finish_inline(
        &self,
        items: &[InlineItem],
        x: i32,
        y: i32,
        width: i32,
        align: TextAlign,
        direction: Direction,
        unicode_bidi: UnicodeBidi,
        text_style: LineTextStyle,
        spans: &[InlineSpan],
        indent: i32,
        ellipsis: bool,
        out: &mut Vec<Node>,
    ) -> i32 {
        let floats = self.floats.borrow();
        let ctx = if floats.boxes.is_empty() {
            None
        } else {
            Some(&*floats)
        };
        layout_inline_flow(
            items,
            x,
            y,
            width,
            align,
            direction,
            unicode_bidi,
            text_style,
            spans,
            ctx,
            indent,
            ellipsis,
            &self.recorder,
            out,
        )
    }

    fn layout_children(
        &mut self,
        children: &[HtmlNode],
        x: i32,
        y: i32,
        width: i32,
        ancestors: &[&Element],
        parent_style: &ComputedStyle,
        mut list: Option<(bool, i32)>,
        element: Option<&Element>,
        out: &mut Vec<Node>,
    ) -> i32 {
        let mut cursor = 0i32;
        let mut inline: Vec<InlineItem> = Vec::new();
        let mut spans: Vec<InlineSpan> = Vec::new();
        let mut prev_margin_bottom = 0i32;
        let mut positioned_nodes: Vec<(i32, u64, (i32, i32, i32, Option<i32>), u64, Vec<Node>)> =
            Vec::new();
        if let Some(owner) = element {
            let owner_ancestors = if ancestors.last().map_or(false, |a| std::ptr::eq(*a, owner)) {
                &ancestors[..ancestors.len() - 1]
            } else {
                ancestors
            };
            let pseudo = self.pseudo_style_for(
                owner,
                owner_ancestors,
                parent_style,
                PseudoElement::Before,
            );
            let content = pseudo.content.as_str();
            if !content.is_empty() {
                inline.push(InlineItem::Text(
                    styled_inline_text(content, &pseudo),
                    pseudo.color,
                    pseudo.font_scale,
                    None,
                    pseudo.text_decoration,
                    pseudo.white_space,
                    line_height_px(&pseudo),
                    pseudo.word_break,
                    pseudo.visibility == Visibility::Visible,
                    pseudo.font_family_css,
                ));
            }
        }
        let ellipsis =
            parent_style.text_overflow == TextOverflow::Ellipsis
                && parent_style.overflow_x != Overflow::Visible;
        for child in children {
            match child {
                HtmlNode::Text(text) => {
                    inline.push(InlineItem::Text(
                        styled_inline_text(text, parent_style),
                        parent_style.color,
                        parent_style.font_scale,
                        None,
                        parent_style.text_decoration,
                        parent_style.white_space,
                        line_height_px(parent_style),
                        parent_style.word_break,
                        parent_style.visibility == Visibility::Visible,
                        parent_style.font_family_css,
                    ));
                }
                HtmlNode::Element(element) => {
                    let style = self.style_for(element, ancestors, parent_style);
                    if style.display == Display::None {
                        continue;
                    }
                    if style.display == Display::Contents {
                        let mut contents_ancestors = ancestors.to_vec();
                        contents_ancestors.push(element);
                        let contents_height = self.layout_children(
                            &element.children,
                            x,
                            y + cursor,
                            width,
                            &contents_ancestors,
                            &style,
                            list,
                            Some(element),
                            out,
                        );
                        cursor += contents_height;
                        continue;
                    }
                    if matches!(style.position, Position::Absolute | Position::Fixed) {
                        if let Some(ctx) = self.incremental.as_ref() {
                            ctx.positioned_seen.set(ctx.positioned_seen.get() + 1);
                        }
                        let (cx, cy, cw, ch) = match (style.position, self.positioned) {
                            (Position::Absolute, Some(block)) => {
                                (block.x, block.y, block.width, block.height)
                            }
                            (Position::Fixed, _) => {
                                (0, 0, self.viewport.0, Some(self.viewport.1))
                            }
                            // No positioned ancestor: the initial containing
                            // block is the viewport at (0, 0), not the parent's
                            // current offset (the desk sits at 0,0 like a
                            // browser, job 00000468).
                            _ => (0, 0, self.viewport.0, Some(self.viewport.1)),
                        };
                        let vertical_basis = ch.unwrap_or(cw);
                        let left = style.left.map(|value| resolve_offset_length(value, cw));
                        let right = style.right.map(|value| resolve_offset_length(value, cw));
                        let top = style.top.map(|value| resolve_offset_length(value, vertical_basis));
                        let bottom = style
                            .bottom
                            .map(|value| resolve_offset_length(value, vertical_basis));
                        // left+right (or top+bottom) with an auto size stretches
                        // the box instead of hugging its content; the fixed
                        // #taskbar spans left:0 right:0 (job 00000447).
                        let mut positioned_style = style;
                        if style.width.is_none() && left.is_some() && right.is_some() {
                            let stretched = (cw
                                - left.unwrap_or(0)
                                - right.unwrap_or(0)
                                - outer_horizontal(&style, cw))
                            .max(0);
                            positioned_style.width = Some(Length::Px(stretched));
                        }
                        if style.height.is_none() && top.is_some() && bottom.is_some() {
                            if let Some(containing_height) = ch {
                                let stretched = (containing_height
                                    - top.unwrap_or(0)
                                    - bottom.unwrap_or(0)
                                    - outer_vertical(&style, containing_height))
                                .max(0);
                                positioned_style.height = Some(stretched);
                            }
                        }
                        let containing_owner = self.positioned.map_or(0, |block| block.owner);
                        let atomic =
                            self.inline_block_atomic(element, ancestors, &positioned_style, cw);
                        let ax = if let Some(left) = left {
                            cx + left
                        } else if let Some(right) = right {
                            cx + cw - right - atomic.width
                        } else {
                            x
                        };
                        let ay = if let Some(top) = top {
                            cy + top
                        } else if let Some(bottom) = bottom {
                            cy + ch.unwrap_or(0) - bottom - atomic.height
                        } else {
                            y + cursor
                        };
                        let mut z_nodes = Vec::new();
                        for mut node in atomic.nodes {
                            shift_node(&mut node, ax, ay);
                            z_nodes.push(node);
                        }
                        positioned_nodes.push((style.z_index, element.dom_node, (cx, cy, cw, ch), containing_owner, z_nodes));
                        self.recorder.merge_shifted(atomic.boxes, ax, ay);
                        continue;
                    }
                    if style.float != FloatSide::None {
                        if let Some(ctx) = self.incremental.as_ref() {
                            ctx.float_seen.set(ctx.float_seen.get() + 1);
                        }
                        if !inline.is_empty() {
                            if inline_run_has_content(&inline) {
                                cursor += self.finish_inline(
                                    &inline,
                                    x,
                                    y + cursor,
                                    width,
                                    parent_style.text_align,
                                    parent_style.direction,
                                    parent_style.unicode_bidi,
                                    LineTextStyle::from_style(parent_style),
                                    &spans,
                                    parent_style.text_indent,
                                    ellipsis,
                                    out,
                                );
                            } else {
                                self.record_spacer_only(
                                    &inline,
                                    &spans,
                                    x,
                                    y + cursor,
                                    width,
                                    parent_style.text_align,
                                );
                            }
                            inline.clear();
                            prev_margin_bottom = 0;
                        }
                        if style.clear != Clear::None {
                            let cleared = self.floats.borrow().clear_y(style.clear, y + cursor);
                            cursor = cursor.max(cleared - y);
                        }
                        let atomic = self.inline_block_atomic(element, ancestors, &style, width);
                        let (fx, fy) = self.floats.borrow_mut().place(
                            style.float,
                            y + cursor,
                            atomic.width,
                            atomic.height,
                            x,
                            width,
                        );
                        for mut node in atomic.nodes {
                            shift_node(&mut node, fx, fy);
                            out.push(node);
                        }
                        self.recorder.merge_shifted(atomic.boxes, fx, fy);
                        continue;
                    }
                    if matches!(style.display, Display::Block | Display::Flex | Display::Grid) {
                        if !inline.is_empty() {
                            if inline_run_has_content(&inline) {
                                cursor += self.finish_inline(
                                    &inline,
                                    x,
                                    y + cursor,
                                    width,
                                    parent_style.text_align,
                                    parent_style.direction,
                                    parent_style.unicode_bidi,
                                    LineTextStyle::from_style(parent_style),
                                    &spans,
                                    parent_style.text_indent,
                                    ellipsis,
                                    out,
                                );
                            } else {
                                self.record_spacer_only(
                                    &inline,
                                    &spans,
                                    x,
                                    y + cursor,
                                    width,
                                    parent_style.text_align,
                                );
                            }
                            inline.clear();
                            prev_margin_bottom = 0;
                        }
                        if style.clear != Clear::None {
                            let cleared = self.floats.borrow().clear_y(style.clear, y + cursor);
                            cursor = cursor.max(cleared - y);
                        }
                        let margin_top =
                            resolve_edges(style.margin, style.margin_percent, width).top;
                        if prev_margin_bottom > 0 && margin_top > 0 {
                            cursor -= prev_margin_bottom.min(margin_top);
                        }
                        if element.tag == "li" {
                            if let Some((_, next_number)) = list.as_mut() {
                                let ordinal = *next_number;
                                *next_number += 1;
                                self.pending_marker = match style.list_style {
                                    ListStyle::Disc => Some("\u{2022}".to_string()),
                                    ListStyle::Decimal => Some(format!("{}.", ordinal)),
                                    ListStyle::None => None,
                                };
                            }
                        }
                        let child_pos = (x, y + cursor);
                        let clean = self
                            .incremental
                            .as_ref()
                            .and_then(|ctx| ctx.dirty)
                            .is_some_and(|dirty| !dirty.contains(&element.dom_node));
                        // A clean child still has to prove its whole subtree's
                        // computed styles are unchanged before its cached
                        // paints are reused: an ancestor attribute or class
                        // change can restyle a descendant through inheritance
                        // or a descendant selector (job 00001357).
                        let clean = clean
                            && self.floats.borrow().is_empty()
                            && self
                                .incremental
                                .as_ref()
                                .and_then(|ctx| ctx.cache.entries.get(&element.dom_node))
                                .is_some_and(|cached| {
                                    cached.styles.is_some_and(|styles| {
                                        self.subtree_style_digest(element, ancestors, &style) == styles
                                    })
                                });
                        if clean {
                            let reused = if let Some(ctx) = self.incremental.as_mut() {
                                if let Some(cached) =
                                    ctx.cache.entries.get(&element.dom_node).cloned()
                                {
                                    if cached.width == width {
                                        let mut elements: HashMap<u64, &Element> = HashMap::new();
                                        collect_subtree_elements(element, &mut elements);
                                        let keys_ok = cached
                                            .boxes
                                            .iter()
                                            .all(|(dn, _)| elements.contains_key(dn))
                                            && cached
                                                .transforms
                                                .iter()
                                                .all(|(dn, _)| elements.contains_key(dn))
                                            && cached
                                                .scrolls
                                                .iter()
                                                .all(|(dn, _)| elements.contains_key(dn))
                                            && cached
                                                .pointer_events
                                                .iter()
                                                .all(|(dn, _)| elements.contains_key(dn))
                                            && cached.positioned.iter().all(
                                                |(dn, _, _, owner, _)| {
                                                    elements.contains_key(dn)
                                                        && elements.contains_key(owner)
                                                },
                                            );
                                        if keys_ok {
                                            let dx = child_pos.0 - cached.origin.0;
                                            let dy = child_pos.1 - cached.origin.1;
                                            for node in &cached.nodes {
                                                let mut n = node.clone();
                                                if dx != 0 || dy != 0 {
                                                    shift_node(&mut n, dx, dy);
                                                }
                                                out.push(n);
                                            }
                                            for (dn, rect) in &cached.boxes {
                                                if let Some(el) = elements.get(dn) {
                                                    let rect = Rect::new(
                                                        rect.x + dx,
                                                        rect.y + dy,
                                                        rect.width,
                                                        rect.height,
                                                    );
                                                    self.recorder.record(*el, rect);
                                                }
                                            }
                                            for (dn, t) in &cached.transforms {
                                                if let Some(el) = elements.get(dn) {
                                                    let t = if dx != 0 || dy != 0 {
                                                        t.conjugated_shift(dx, dy)
                                                    } else {
                                                        *t
                                                    };
                                                    self.recorder.record_transform(*el, t);
                                                }
                                            }
                                            for (dn, (sw, sh)) in &cached.scrolls {
                                                if let Some(el) = elements.get(dn) {
                                                    self.recorder.record_scroll(*el, *sw, *sh);
                                                }
                                            }
                                            for (dn, pe) in &cached.pointer_events {
                                                if let Some(el) = elements.get(dn) {
                                                    self.recorder.record_pointer_events(*el, *pe);
                                                }
                                            }
                                            for (dn, z, containing, owner, nodes) in &cached.positioned
                                            {
                                                let mut shifted = nodes.clone();
                                                let mut containing = *containing;
                                                if dx != 0 || dy != 0 {
                                                    for n in &mut shifted {
                                                        shift_node(n, dx, dy);
                                                    }
                                                    containing.0 += dx;
                                                    containing.1 += dy;
                                                }
                                                self.recorder.record_positioned_block(
                                                    *dn, *z, containing, *owner, &shifted,
                                                );
                                            }
                                            if !cached.positioned.is_empty() {
                                                ctx.positioned_seen.set(
                                                    ctx.positioned_seen.get()
                                                        + cached.positioned.len() as u32,
                                                );
                                            }
                                            self.pending_marker = None;
                                            prev_margin_bottom = resolve_edges(
                                                style.margin,
                                                style.margin_percent,
                                                width,
                                            )
                                            .bottom;
                                            cursor += cached.outer_height;
                                            ctx.cache.reused += 1;
                                            true
                                        } else {
                                            false
                                        }
                                    } else {
                                        false
                                    }
                                } else {
                                    false
                                }
                            } else {
                                false
                            };
                            if reused {
                                continue;
                            }
                        }
                        let mut next = ancestors.to_vec();
                        next.push(element);
                        let start = out.len();
                        let pos_before = self.positioned_seen_for_cache();
                        let float_before = self.float_seen_for_cache();
                        let slots_before = self.canvas_slots_len();
                        self.recorder.begin_scope();
                        let moved = self.layout_block(
                            element,
                            &style,
                            &next,
                            x,
                            y + cursor,
                            width,
                            out,
                        );
                        let placed = self.recorder.end_scope();
                        let final_placed;
                        let mut relative_shift = (0i32, 0i32);
                        if matches!(style.position, Position::Relative | Position::Sticky) {
                            let (dx, dy) = relative_offset(&style, width);
                            if dx != 0 || dy != 0 {
                                for node in &mut out[start..] {
                                    shift_node(node, dx, dy);
                                }
                                final_placed = self.recorder.merge_shifted(placed, dx, dy);
                                relative_shift = (dx, dy);
                            } else {
                                self.recorder.merge(placed.clone());
                                final_placed = placed;
                            }
                        } else {
                            self.recorder.merge(placed.clone());
                            final_placed = placed;
                        }
                        let positioned_seen = self.positioned_seen_for_cache() != pos_before;
                        let mut positioned: Vec<(
                            u64,
                            i32,
                            (i32, i32, i32, Option<i32>),
                            u64,
                            Vec<Node>,
                        )> = Vec::new();
                        let mut positioned_ok = true;
                        if positioned_seen {
                            let mut ptr_to_dom: HashMap<usize, u64> = HashMap::new();
                            collect_subtree_ptr_doms(element, &mut ptr_to_dom);
                            let doms: std::collections::HashSet<u64> =
                                ptr_to_dom.values().copied().collect();
                            let (rx, ry) = relative_shift;
                            for (dn, rec) in self.recorder.positioned_records_for(&doms) {
                                if rec.owner == 0 || !doms.contains(&rec.owner) {
                                    // The containing block lives outside this
                                    // child, so the record's paints do not move
                                    // with it: keep the full relayout.
                                    positioned_ok = false;
                                    break;
                                }
                                let mut nodes = rec.nodes;
                                let mut containing = rec.containing;
                                if rx != 0 || ry != 0 {
                                    for n in &mut nodes {
                                        shift_node(n, rx, ry);
                                    }
                                    containing.0 += rx;
                                    containing.1 += ry;
                                    self.recorder.record_positioned_block(
                                        dn, rec.z_index, containing, rec.owner, &nodes,
                                    );
                                }
                                positioned.push((dn, rec.z_index, containing, rec.owner, nodes));
                            }
                        }
                        let storable = positioned_ok
                            && self.float_seen_for_cache() == float_before
                            && self.canvas_slots_len() == slots_before
                            && self.floats.borrow().is_empty();
                        let styles = if storable {
                            Some(self.subtree_style_digest(element, ancestors, &style))
                        } else {
                            None
                        };
                        if let Some(ctx) = self.incremental.as_mut() {
                            if storable {
                                let mut ptr_to_dom: HashMap<usize, u64> = HashMap::new();
                                collect_subtree_ptr_doms(element, &mut ptr_to_dom);
                                let mut boxes = Vec::new();
                                let mut transforms = Vec::new();
                                let mut scrolls = Vec::new();
                                let mut pointer_events = Vec::new();
                                for (ptr, rect) in &final_placed {
                                    if let Some(dn) = ptr_to_dom.get(ptr).copied() {
                                        boxes.push((dn, *rect));
                                        if let Some(t) = self.recorder.transform_for(*ptr) {
                                            transforms.push((dn, t));
                                        }
                                        if let Some(s) = self.recorder.scroll_for(*ptr) {
                                            scrolls.push((dn, s));
                                        }
                                        if let Some(pe) = self.recorder.pointer_events_for(*ptr) {
                                            pointer_events.push((dn, pe));
                                        }
                                    }
                                }
                                let nodes = out[start..].to_vec();
                                ctx.cache.entries.insert(
                                    element.dom_node,
                                    CachedChildLayout {
                                        origin: child_pos,
                                        width,
                                        outer_height: moved,
                                        nodes,
                                        boxes,
                                        scrolls,
                                        transforms,
                                        pointer_events,
                                        positioned,
                                        styles,
                                    },
                                );
                            } else {
                                ctx.cache.entries.remove(&element.dom_node);
                            }
                        }
                        prev_margin_bottom =
                            resolve_edges(style.margin, style.margin_percent, width).bottom;
                        cursor += moved;
                    } else if style.display == Display::InlineBlock {
                        let atomic =
                            self.inline_block_atomic(element, ancestors, &style, width);
                        inline.push(InlineItem::Atomic(atomic));
                    } else {
                        self.collect_inline(
                            element,
                            ancestors,
                            &style,
                            &mut inline,
                            &mut spans,
                            None,
                            width,
                        );
                    }
                }
            }
        }
        if let Some(owner) = element {
            let owner_ancestors = if ancestors.last().map_or(false, |a| std::ptr::eq(*a, owner)) {
                &ancestors[..ancestors.len() - 1]
            } else {
                ancestors
            };
            let pseudo = self.pseudo_style_for(
                owner,
                owner_ancestors,
                parent_style,
                PseudoElement::After,
            );
            let content = pseudo.content.as_str();
            if !content.is_empty() {
                inline.push(InlineItem::Text(
                    styled_inline_text(content, &pseudo),
                    pseudo.color,
                    pseudo.font_scale,
                    None,
                    pseudo.text_decoration,
                    pseudo.white_space,
                    line_height_px(&pseudo),
                    pseudo.word_break,
                    pseudo.visibility == Visibility::Visible,
                    pseudo.font_family_css,
                ));
            }
        }
        if !inline.is_empty() && inline_run_has_content(&inline) {
            cursor += self.finish_inline(
                &inline,
                x,
                y + cursor,
                width,
                parent_style.text_align,
                parent_style.direction,
                parent_style.unicode_bidi,
                LineTextStyle::from_style(parent_style),
                &spans,
                parent_style.text_indent,
                ellipsis,
                out,
            );
        } else if !inline.is_empty() {
            self.record_spacer_only(
                &inline,
                &spans,
                x,
                y + cursor,
                width,
                parent_style.text_align,
            );
        }
        positioned_nodes.sort_by_key(|(z, _, _, _, _)| *z);
        for (z, dom_node, containing, owner, nodes) in positioned_nodes {
            self.recorder.record_positioned_block(dom_node, z, containing, owner, &nodes);
            out.extend(nodes);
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
        let marker = self.pending_marker.take();
        let node_start = out.len();
        self.recorder.begin_scope();
        let paints = style.visibility == Visibility::Visible;
        let margin = resolve_edges(style.margin, style.margin_percent, available_width);
        let padding = resolve_edges(style.padding, style.padding_percent, available_width);
        let border = style.border;
        let box_y = y + margin.top;
        let outer_width = (available_width - margin.left - margin.right).max(0);
        let mut content_width = match style.width {
            Some(width) => {
                let declared = resolve_length(width, available_width);
                if style.box_sizing == BoxSizing::BorderBox {
                    (declared - padding.left - padding.right - border.left - border.right).max(0)
                } else {
                    declared
                }
            }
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
        // `aspect-ratio` derives an auto height from the used width (the border
        // box under `border-box`, the content box otherwise).
        let aspect_height = match style.aspect_ratio {
            Some((width_ratio, height_ratio))
                if width_ratio > 0 && height_ratio > 0 && style.height.is_none() =>
            {
                let basis = if style.box_sizing == BoxSizing::BorderBox {
                    border_width
                } else {
                    content_width
                };
                let derived =
                    ((basis as i64 * height_ratio as i64) / width_ratio as i64) as i32;
                let inset = if style.box_sizing == BoxSizing::BorderBox {
                    border.top + padding.top + padding.bottom + border.bottom
                } else {
                    0
                };
                Some((derived - inset).max(0))
            }
            _ => None,
        };
        let replaced_height = match style.replaced_intrinsic_size {
            Some((intrinsic_width, intrinsic_height))
                if intrinsic_width > 0
                    && intrinsic_height > 0
                    && content_width != intrinsic_width =>
            {
                Some(
                    ((intrinsic_height as i64 * content_width as i64) / intrinsic_width as i64)
                        .max(1) as i32,
                )
            }
            _ => None,
        };
        // `height: N%` resolves against the nearest positioned containing
        // block's definite content height (the companion's fixed 72x86 box
        // holds its `height: 100%` canvas host and canvas).
        let containing_height = if matches!(style.position, Position::Absolute | Position::Fixed) {
            self.positioned.and_then(|block| block.height)
        } else {
            self.parent_height
                .or_else(|| self.positioned.and_then(|block| block.height))
        };
        let percent_height = style.height_percent.and_then(|pct| {
            containing_height.map(|basis| ((basis as i64 * pct as i64) / 100).max(0) as i32)
        });
        let calc_height = style.height_calc.and_then(|length| {
            containing_height.map(|basis| resolve_length(length, basis).max(0))
        });
        let border_box_inset = if style.box_sizing == BoxSizing::BorderBox {
            border.top + border.bottom + padding.top + padding.bottom
        } else {
            0
        };
        let css_height = percent_height.or(calc_height).or(style.height);
        let declared_height = replaced_height
            .or_else(|| css_height.map(|height| (height - border_box_inset).max(0)))
            .or(aspect_height);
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
        let saved_positioned = self.positioned;
        if matches!(style.position, Position::Relative | Position::Absolute | Position::Sticky | Position::Fixed) {
            self.positioned = Some(PositionedBlock {
                x: content_x,
                y: content_y,
                width: content_width,
                height: declared_height,
                owner: element.dom_node,
            });
        }
        let definite_content_height = declared_height.map(|mut height| {
            if let Some(min_height) = style.min_height {
                height = height.max((min_height - border_box_inset).max(0));
            }
            if let Some(max_height) = style.max_height {
                height = height.min((max_height - border_box_inset).max(0));
            }
            height.max(0)
        });
        let saved_parent_height = self.parent_height;
        self.parent_height = definite_content_height;
        let mut children = Vec::new();
        let content_height = if let Some(mut label) = control_label(element) {
            let mut placeholder = false;
            if label.is_empty() {
                if let Some(text) = control_placeholder(element) {
                    label = text;
                    placeholder = true;
                }
            }
            if element.tag == "img" {
                label = fit_alt_text(&label, content_width, style.font_scale, style.font_family_css.as_str());
            }
            let mut height = 0;
            if !label.is_empty() {
                let scale = style.font_scale;
                if paints {
                    let width = text::engine_for(style.font_family_css.as_str())
                        .width(&label, scale)
                        .min(content_width)
                        .max(1);
                    children.push(text::text_node(
                        Rect::new(content_x, content_y, width, scale * GLYPH_HEIGHT),
                        &label,
                        if placeholder {
                            Color::rgba(117, 117, 117, 255)
                        } else {
                            style.color
                        },
                        scale,
                    ));
                }
                height = scale * (GLYPH_HEIGHT + 1);
            }
            if paints {
                if let Some(caret) = control_caret(element) {
                    let scale = style.font_scale;
                    let prefix: String = if placeholder {
                        String::new()
                    } else {
                        label.chars().take(caret).collect()
                    };
                    let offset = if prefix.is_empty() {
                        0
                    } else {
                        text::engine_for(style.font_family_css.as_str()).width(&prefix, scale)
                    };
                    let caret_x = (content_x + offset)
                        .clamp(content_x, content_x + (content_width - 1).max(0));
                    children.push(Node::fill(
                        Rect::new(caret_x, content_y, 1, (scale * GLYPH_HEIGHT).max(1)),
                        style.color,
                    ));
                }
            }
            height
        } else if style.display == Display::Flex {
            self.layout_flex_children(
                &element.children,
                content_x,
                content_y,
                content_width,
                style,
                ancestors,
                &mut children,
            )
        } else if style.display == Display::Grid {
            self.layout_grid_children(
                &element.children,
                content_x,
                content_y,
                content_width,
                style,
                ancestors,
                &mut children,
            )
        } else {
            let list = if element.tag == "ul" || element.tag == "ol" {
                let ordered = element.tag == "ol";
                let start = element
                    .attr("start")
                    .and_then(|value| value.trim().parse::<i32>().ok())
                    .unwrap_or(1);
                Some((ordered, start))
            } else {
                None
            };
            self.layout_children(
                &element.children,
                content_x,
                content_y,
                content_width,
                ancestors,
                style,
                list,
                Some(element),
                &mut children,
            )
        };
        let natural_content_height = content_height;
        // An explicit `height` fixes the content box; taller children overflow
        // unless overflow clips them. `min-height` below still raises it.
        let mut content_height = declared_height.unwrap_or(content_height);
        if let Some(min_height) = style.min_height {
            content_height = content_height.max((min_height - border_box_inset).max(0));
        }
        if let Some(max_height) = style.max_height {
            content_height = content_height.min((max_height - border_box_inset).max(0));
        }
        let box_height = border.top + padding.top + content_height + padding.bottom + border.bottom;
        let mut child_boxes = self.recorder.end_scope();
        let inner_x = box_x + border.left;
        let inner_y = box_y + border.top;
        let inner_width = (border_width - border.left - border.right).max(0);
        let inner_height = (box_height - border.top - border.bottom).max(0);
        let border_color = style.border_color.unwrap_or(style.color);
        let has_border = border.top > 0 || border.right > 0 || border.bottom > 0 || border.left > 0;
        // Percentage radii (`border-radius: 50%`) resolve against the border box.
        // The painter uses circular arcs, so a percentage resolves against the
        // smaller side: on a square dot `50%` is exactly half, yielding a circle.
        let radius_box = border_width.min(box_height).max(0);
        let corner_radius = |i: usize| -> i32 {
            if style.border_radius_pct[i] >= 0 {
                (radius_box as i64 * style.border_radius_pct[i] as i64 / 100) as i32
            } else {
                style.border_radius[i].max(0)
            }
        };
        let radii = [
            corner_radius(0),
            corner_radius(1),
            corner_radius(2),
            corner_radius(3),
        ];
        let has_radius = radii.iter().any(|&radius| radius > 0);
        if paints {
            if let Some(shadow) = style.box_shadow {
                let spread = shadow.spread;
                let width = border_width + spread * 2;
                let height = box_height + spread * 2;
                if width > 0 && height > 0 {
                    let rect = Rect::new(
                        box_x + shadow.dx - spread,
                        box_y + shadow.dy - spread,
                        width,
                        height,
                    );
                    if has_radius {
                        let shadow_radii = [
                            (radii[0] + spread).max(0),
                            (radii[1] + spread).max(0),
                            (radii[2] + spread).max(0),
                            (radii[3] + spread).max(0),
                        ];
                        out.push(Node::rounded_corners(rect, shadow_radii, shadow.color));
                    } else {
                        out.push(Node::fill(rect, shadow.color));
                    }
                }
            }
        }
        if !paints {
            // visibility: hidden keeps the box in layout but paints nothing.
        } else if has_radius && (style.background.is_some() || !has_border) {
            if border_width > 0 && box_height > 0 {
                if has_border {
                    out.push(Node::rounded_corners(
                        Rect::new(box_x, box_y, border_width, box_height),
                        radii,
                        border_color,
                    ));
                }
                if let Some(background) = style.background {
                    let extra = if style.background_clip == BackgroundClip::ContentBox {
                        padding
                    } else {
                        Edges::default()
                    };
                    let inset_l = if has_border { border.left } else { 0 } + extra.left;
                    let inset_t = if has_border { border.top } else { 0 } + extra.top;
                    let inset_r = if has_border { border.right } else { 0 } + extra.right;
                    let inset_b = if has_border { border.bottom } else { 0 } + extra.bottom;
                    let inner_width = (border_width - inset_l - inset_r).max(0);
                    let inner_height = (box_height - inset_t - inset_b).max(0);
                    let inner_radii = [
                        (radii[0] - border.top.max(border.left)).max(0),
                        (radii[1] - border.top.max(border.right)).max(0),
                        (radii[2] - border.bottom.max(border.right)).max(0),
                        (radii[3] - border.bottom.max(border.left)).max(0),
                    ];
                    if inner_width > 0 && inner_height > 0 {
                        out.push(Node::rounded_corners(
                            Rect::new(box_x + inset_l, box_y + inset_t, inner_width, inner_height),
                            inner_radii,
                            background,
                        ));
                    }
                }
            }
        } else {
            if let Some(background) = style.background {
                let (bx, by, bw, bh) = match style.background_clip {
                    BackgroundClip::BorderBox => (box_x, box_y, border_width, box_height),
                    BackgroundClip::PaddingBox => (inner_x, inner_y, inner_width, inner_height),
                    BackgroundClip::ContentBox => (
                        inner_x + padding.left,
                        inner_y + padding.top,
                        (inner_width - padding.left - padding.right).max(0),
                        (inner_height - padding.top - padding.bottom).max(0),
                    ),
                };
                if bw > 0 && bh > 0 {
                    out.push(Node::fill(Rect::new(bx, by, bw, bh), background));
                }
            }
            if let Some(gradient) = style.background_image {
                let inner_w = (border_width - border.left - border.right).max(0);
                let inner_h = (box_height - border.top - border.bottom).max(0);
                if inner_w > 0 && inner_h > 0 {
                    paint_linear_gradient(
                        out,
                        Rect::new(
                            box_x + border.left,
                            box_y + border.top,
                            inner_w,
                            inner_h,
                        ),
                        &gradient,
                    );
                }
            }
            if let Some(image) = self.image_for_src(style.background_url.as_str()) {
                let inner_w = (border_width - border.left - border.right).max(0);
                let inner_h = (box_height - border.top - border.bottom).max(0);
                if inner_w > 0 && inner_h > 0 {
                    paint_background_image(
                        out,
                        &image,
                        Rect::new(box_x + border.left, box_y + border.top, inner_w, inner_h),
                        style,
                    );
                }
            }
            let colors = [
                style.border_colors[0].or(style.border_color).unwrap_or(style.color),
                style.border_colors[1].or(style.border_color).unwrap_or(style.color),
                style.border_colors[2].or(style.border_color).unwrap_or(style.color),
                style.border_colors[3].or(style.border_color).unwrap_or(style.color),
            ];
            let styles = [
                style.border_styles[0].unwrap_or(style.border_style),
                style.border_styles[1].unwrap_or(style.border_style),
                style.border_styles[2].unwrap_or(style.border_style),
                style.border_styles[3].unwrap_or(style.border_style),
            ];
            paint_border_sides(
                box_x,
                box_y,
                border_width,
                box_height,
                border,
                colors,
                styles,
                out,
            );
        }
        if paints && style.outline_style != BorderStyle::None && style.outline_width > 0 {
            // The outline wraps the border box at `outline-offset` outside it.
            let extent = style.outline_width + style.outline_offset;
            let outer_x = box_x - extent;
            let outer_y = box_y - extent;
            let outer_w = border_width + extent * 2;
            let outer_h = box_height + extent * 2;
            if outer_w > 0 && outer_h > 0 {
                let edges = Edges {
                    top: style.outline_width,
                    right: style.outline_width,
                    bottom: style.outline_width,
                    left: style.outline_width,
                };
                paint_border(
                    outer_x,
                    outer_y,
                    outer_w,
                    outer_h,
                    edges,
                    style.outline_color.unwrap_or(style.color),
                    style.outline_style,
                    out,
                );
            }
        }
        if paints {
            paint_control_extras(
                element,
                style,
                content_x,
                content_y,
                content_width,
                content_height,
                out,
            );
        }
        if paints && element.tag == "img" {
            if let Some(src) = element.attr("src") {
                if let Some(image) = self.image_for_src(src) {
                    let box_rect = Rect::new(
                        content_x,
                        content_y,
                        content_width.max(1),
                        content_height.max(1),
                    );
                    let drawn = object_fit_rect(style, box_rect, image.width, image.height);
                    let mut node = Node::image(drawn, (*image).clone()).with_clip(box_rect);
                    // Clip the picture to the content box's rounded corners too:
                    // Qt WebEngine and WebKitGTK round the image itself inside
                    // its border, not only the border ring behind it.
                    let content_radii = [
                        (radii[0] - border.top.max(border.left) - padding.top.max(padding.left))
                            .max(0),
                        (radii[1] - border.top.max(border.right) - padding.top.max(padding.right))
                            .max(0),
                        (radii[2]
                            - border.bottom.max(border.right)
                            - padding.bottom.max(padding.right))
                            .max(0),
                        (radii[3]
                            - border.bottom.max(border.left)
                            - padding.bottom.max(padding.left))
                            .max(0),
                    ];
                    if content_radii.iter().any(|&radius| radius > 0) {
                        node = node.with_clip_radii(content_radii);
                    }
                    out.push(node);
                }
            }
        }
        if paints && element.tag == "canvas" {
            if let (Some(canvases), Some(id)) =
                (self.canvases, element.attr("data-jawn-canvas"))
            {
                if let Ok(canvas_id) = id.trim().parse::<u32>() {
                    let bounds = Rect::new(
                        content_x,
                        content_y,
                        content_width.max(1),
                        content_height.max(1),
                    );
                    if let Some((node, image)) = canvases.scene_node_shared(canvas_id, bounds) {
                        if let Some(slots) = self.canvas_slots.as_deref_mut() {
                            slots.push(CanvasPlacement {
                                canvas_id,
                                bounds,
                                image,
                            });
                        }
                        out.push(node);
                    }
                }
            }
        }
        if paints && is_checkable_control(element) && element.attr("checked").is_some() {
            let inset = if input_kind(element) == "radio" { 3 } else { 2 };
            let inner_width = (content_width - inset * 2).max(0);
            let inner_height = (content_height - inset * 2).max(0);
            if inner_width > 0 && inner_height > 0 {
                out.push(Node::fill(
                    Rect::new(
                        content_x + inset,
                        content_y + inset,
                        inner_width,
                        inner_height,
                    ),
                    style.color,
                ));
            }
        }
        if let Some(marker) = marker {
            if paints {
                let scale = style.font_scale.max(1);
                let width = text::engine_for(style.font_family_css.as_str())
                    .width(&marker, scale)
                    .max(1);
                let marker_x = (content_x - width - 4).max(0);
                children.push(text::text_node(
                    Rect::new(marker_x, content_y, width, scale * GLYPH_HEIGHT),
                    &marker,
                    style.color,
                    scale,
                ));
            }
        }
        let mut children_right = content_x;
        let mut children_bottom = content_y;
        for node in &children {
            children_right = children_right.max(node.bounds.x + node.bounds.width);
            children_bottom = children_bottom.max(node.bounds.y + node.bounds.height);
        }
        for (_, rect) in &child_boxes {
            children_right = children_right.max(rect.x + rect.width);
            children_bottom = children_bottom.max(rect.y + rect.height);
        }
        let scrollable_x = matches!(
            style.overflow_x,
            Overflow::Hidden | Overflow::Scroll | Overflow::Auto
        );
        let scrollable_y = matches!(
            style.overflow_y,
            Overflow::Hidden | Overflow::Scroll | Overflow::Auto
        );
        let scroll_width = if scrollable_x {
            inner_width.max(children_right - inner_x)
        } else {
            inner_width
        };
        let scroll_height = if scrollable_y {
            inner_height.max(children_bottom - inner_y)
        } else {
            inner_height
        };
        let max_scroll_x = (scroll_width - inner_width).max(0);
        let max_scroll_y = (scroll_height - inner_height).max(0);
        let scroll_x = if scrollable_x {
            element.scroll_left.clamp(0, max_scroll_x)
        } else {
            0
        };
        let scroll_y = if scrollable_y {
            element.scroll_top.clamp(0, max_scroll_y)
        } else {
            0
        };
        if scroll_x != 0 || scroll_y != 0 {
            let dx = -scroll_x;
            let dy = -scroll_y;
            for node in &mut children {
                shift_node(node, dx, dy);
            }
            for (_, rect) in &mut child_boxes {
                *rect = Rect::new(rect.x + dx, rect.y + dy, rect.width, rect.height);
            }
        }
        let overflowing_x = children_right > inner_x + inner_width;
        let overflowing_y = natural_content_height > content_height;
        self.recorder.record_scroll(element, scroll_width, scroll_height);
        self.recorder.record_pointer_events(element, style.pointer_events);
        self.recorder
            .record(element, Rect::new(box_x, box_y, border_width, box_height));
        if element.tag == "svg" {
            svg_layout::record_svg_subtree_boxes(
                self,
                element,
                &style,
                ancestors,
                Rect::new(box_x, box_y, border_width, box_height),
                &self.recorder,
            );
        }
        self.recorder.merge(child_boxes);
        let clip_x = matches!(
            style.overflow_x,
            Overflow::Clip | Overflow::Hidden | Overflow::Scroll | Overflow::Auto
        );
        let clip_y = matches!(
            style.overflow_y,
            Overflow::Clip | Overflow::Hidden | Overflow::Scroll | Overflow::Auto
        );
        if clip_x || clip_y {
            let clip = clip_rect(inner_x, inner_y, inner_width, inner_height, clip_x, clip_y);
            for node in &mut children {
                node.clip = Some(match node.clip {
                    Some(existing) => existing.intersect(clip),
                    None => clip,
                });
            }
        }
        out.extend(children);
        if paints && !style.scrollbar_hidden && matches!(style.overflow_y, Overflow::Scroll | Overflow::Auto) {
            if inner_width >= 4 && inner_height > 0 {
                if overflowing_y || style.overflow_y == Overflow::Scroll {
                    let track_x = inner_x + inner_width - 4;
                    out.push(Node::fill(
                        Rect::new(track_x, inner_y, 4, inner_height),
                        Color::rgba(192, 192, 192, 255),
                    ));
                    let thumb_height = if overflowing_y {
                        (((inner_height as i64) * (content_height as i64))
                            / (natural_content_height.max(1) as i64))
                            .max(4)
                            .min(inner_height as i64) as i32
                    } else {
                        inner_height
                    };
                    out.push(Node::fill(
                        Rect::new(track_x, inner_y, 4, thumb_height),
                        Color::rgba(128, 128, 128, 255),
                    ));
                }
            }
        }
        if paints && !style.scrollbar_hidden && matches!(style.overflow_x, Overflow::Scroll | Overflow::Auto) {
            if inner_width > 0 && inner_height >= 4 {
                if overflowing_x || style.overflow_x == Overflow::Scroll {
                    let track_y = inner_y + inner_height - 4;
                    out.push(Node::fill(
                        Rect::new(inner_x, track_y, inner_width, 4),
                        Color::rgba(192, 192, 192, 255),
                    ));
                    let thumb_width = if overflowing_x {
                        let natural_width = (children_right - content_x).max(1);
                        (((inner_width as i64) * (inner_width as i64))
                            / (natural_width as i64))
                            .max(4)
                            .min(inner_width as i64) as i32
                    } else {
                        inner_width
                    };
                    out.push(Node::fill(
                        Rect::new(inner_x, track_y, thumb_width, 4),
                        Color::rgba(128, 128, 128, 255),
                    ));
                }
            }
        }
        if let Some(matrix) = apply_element_paint(
            style,
            Rect::new(box_x, box_y, border_width, box_height),
            &mut out[node_start..],
        ) {
            self.recorder.record_transform(element, matrix);
        }
        self.positioned = saved_positioned;
        self.parent_height = saved_parent_height;
        margin.top + box_height + margin.bottom
    }

    /// Lay out an `inline-block` element at the origin: shrink-to-fit or its
    /// declared width (clamped to the line), with its own block box painted.
    fn inline_block_atomic(
        &mut self,
        element: &Element,
        ancestors: &[&Element],
        style: &ComputedStyle,
        basis: i32,
    ) -> InlineAtomic {
        let intrinsic = self.intrinsic_content_width(element, style, ancestors, basis);
        let outer = outer_horizontal(style, basis);
        let mut content_width = match style.width {
            Some(width) => {
                let declared = resolve_length(width, basis);
                if style.box_sizing == BoxSizing::BorderBox {
                    (declared - outer).max(0)
                } else {
                    declared
                }
            }
            None => intrinsic,
        };
        if let Some(min_width) = style.min_width {
            let minimum = resolve_length(min_width, basis);
            let minimum = if style.box_sizing == BoxSizing::BorderBox {
                (minimum - outer).max(0)
            } else {
                minimum
            };
            content_width = content_width.max(minimum);
        }
        if let Some(max_width) = style.max_width {
            let maximum = resolve_length(max_width, basis);
            let maximum = if style.box_sizing == BoxSizing::BorderBox {
                (maximum - outer).max(0)
            } else {
                maximum
            };
            content_width = content_width.min(maximum);
        }
        let fit = (basis - outer).max(0);
        let content_width = content_width.min(fit);
        let used_width = if style.box_sizing == BoxSizing::BorderBox {
            content_width + outer
        } else {
            content_width
        };
        let mut sized = *style;
        sized.width = Some(Length::Px(used_width));
        let mut next = ancestors.to_vec();
        next.push(element);
        let mut nodes = Vec::new();
        // An inline-block establishes its own formatting context: parent
        // floats do not narrow its inner lines.
        self.recorder.begin_scope();
        let saved = self.floats.replace(FloatContext::new());
        let saved_positioned = self.positioned;
        // An absolutely/fixed positioned inline-level box still resolves its
        // percentage height against the positioned ancestor's content box.
        if !matches!(style.position, Position::Absolute | Position::Fixed) {
            self.positioned = None;
        }
        let outer_height = self.layout_block(element, &sized, &next, 0, 0, basis, &mut nodes);
        self.positioned = saved_positioned;
        self.floats.replace(saved);
        let mut boxes = self.recorder.end_scope();
        if matches!(style.position, Position::Relative | Position::Sticky) {
            let (dx, dy) = relative_offset(style, basis);
            if dx != 0 || dy != 0 {
                for node in &mut nodes {
                    shift_node(node, dx, dy);
                }
                for (_, rect) in &mut boxes {
                    *rect = Rect::new(rect.x + dx, rect.y + dy, rect.width, rect.height);
                }
            }
        }
        InlineAtomic {
            width: content_width + outer_horizontal(style, basis),
            height: outer_height,
            vertical_align: style.vertical_align,
            nodes,
            boxes,
            span: None,
        }
    }

    /// Collect flex/grid items from `children`, promoting `display:contents`
    /// wrappers (job 00000635): a wrapper contributes its children as items
    /// of this container, inheriting through the wrapper's computed style
    /// and keeping it in their ancestor chain.
    fn collect_flow_items<'tree>(
        &self,
        children: &'tree [HtmlNode],
        ancestors: &[&'tree Element],
        parent_style: &ComputedStyle,
        items: &mut Vec<FlexItem<'tree>>,
    ) {
        for child in children {
            match child {
                HtmlNode::Text(text) => {
                    if text.trim().is_empty() {
                        continue;
                    }
                    items.push(FlexItem {
                        source: FlexSource::Text(text),
                        style: ComputedStyle::for_tag("span", parent_style),
                    });
                }
                HtmlNode::Element(element) => {
                    let style = self.style_for(element, ancestors, parent_style);
                    if style.display == Display::None {
                        continue;
                    }
                    if style.display == Display::Contents {
                        let mut contents_ancestors = ancestors.to_vec();
                        contents_ancestors.push(element);
                        self.collect_flow_items(
                            &element.children,
                            &contents_ancestors,
                            &style,
                            items,
                        );
                        continue;
                    }
                    items.push(FlexItem {
                        source: FlexSource::Element(element, ancestors.to_vec()),
                        style,
                    });
                }
            }
        }
    }

    /// Lay out a grid container: explicit `grid-template-columns`/`-rows`
    /// tracks (px, %, `fr` or auto), `grid-column`/`grid-row` spans and explicit
    /// placement, row-major auto-placement, `column-gap`/`row-gap`,
    /// `justify-content` for leftover track space and `align-items`
    /// stretch/alignment per row, with named `grid-template-areas` placement.
    fn layout_grid_children<'tree>(
        &mut self,
        children: &'tree [HtmlNode],
        x: i32,
        y: i32,
        width: i32,
        container: &ComputedStyle,
        ancestors: &[&'tree Element],
        out: &mut Vec<Node>,
    ) -> i32 {
        let mut items: Vec<FlexItem<'tree>> = Vec::new();
        self.collect_flow_items(children, ancestors, container, &mut items);
        if items.is_empty() {
            return 0;
        }
        // `order` sorts items ascending, keeping source order for ties.
        items.sort_by_key(|item| item.style.order);
        let column_gap = container.column_gap.max(0);
        let row_gap = container.row_gap.max(0);
        let width = width.max(0);
        let mut columns: Vec<GridTrack> = container.grid_columns.tracks().to_vec();
        if columns.iter().any(|track| matches!(track, GridTrack::AutoFit(_))) {
            let mut expanded = Vec::new();
            for track in columns {
                if let GridTrack::AutoFit(size) = track {
                    let count = if size <= 0 {
                        1
                    } else {
                        ((width + column_gap) / (size + column_gap)).max(1) as usize
                    };
                    for _ in 0..count.min(MAX_GRID_TRACKS) {
                        expanded.push(GridTrack::Px(size));
                    }
                } else {
                    expanded.push(track);
                }
            }
            columns = expanded;
        }
        let base_rows = container.grid_rows.tracks().len();
        let (placements, column_count) = place_grid_items(
            &items,
            columns.len().max(1).max(container.grid_areas.cols()),
            base_rows,
            &container.grid_areas,
            container.grid_auto_flow,
        );

        // 1. Resolve fixed/percentage tracks, then auto tracks from the widest
        //    item in each column, and give `fr` tracks the remaining space.
        let gap_total = column_gap.saturating_mul((column_count as i32 - 1).max(0));
        let mut col_widths: Vec<i32> = vec![0; column_count];
        let mut fr_weight: Vec<i32> = vec![0; column_count];
        let mut fr_total = 0i32;
        let mut auto_cols: Vec<usize> = Vec::new();
        for (c, track) in (0..column_count).map(|c| (c, columns.get(c).copied())) {
            match track {
                Some(GridTrack::Px(px)) => col_widths[c] = px.max(0),
                Some(GridTrack::AutoFit(px)) => col_widths[c] = px.max(0),
                Some(GridTrack::Percent(pct)) => {
                    col_widths[c] = ((width as i64 * pct as i64) / 100).max(0) as i32;
                }
                Some(GridTrack::Fr(weight)) => {
                    fr_weight[c] = weight.max(1);
                    fr_total += fr_weight[c];
                }
                Some(GridTrack::Auto) | None => auto_cols.push(c),
            }
        }
        for (i, item) in items.iter().enumerate() {
            let cell = &placements[i];
            let auto_in_span: Vec<usize> = (cell.column..cell.column + cell.column_span)
                .filter(|c| auto_cols.contains(c))
                .collect();
            if auto_in_span.is_empty() {
                continue;
            }
            let wanted = match &item.source {
                FlexSource::Text(text) => collapsed_text_width(text, item.style.font_scale, item.style.font_family_css.as_str()),
                FlexSource::Element(element, chain) => {
                    self.intrinsic_content_width(element, &item.style, chain, width)
                }
            } + outer_horizontal(&item.style, width);
            let current_span: i32 = (cell.column..cell.column + cell.column_span)
                .map(|c| col_widths.get(c).copied().unwrap_or(0))
                .sum::<i32>()
                + column_gap * (cell.column_span as i32 - 1).max(0);
            if wanted > current_span {
                let deficit = wanted - current_span;
                let share = (deficit + auto_in_span.len() as i32 - 1) / auto_in_span.len() as i32;
                for c in auto_in_span {
                    if let Some(width) = col_widths.get_mut(c) {
                        *width += share;
                    }
                }
            }
        }
        let resolved_total: i32 = col_widths.iter().sum();
        let remaining = (width - gap_total - resolved_total).max(0);
        if fr_total > 0 {
            let last_fr = (0..column_count).rev().find(|&c| fr_weight[c] > 0);
            let mut given = 0i32;
            for c in 0..column_count {
                if fr_weight[c] == 0 {
                    continue;
                }
                let share = if Some(c) == last_fr {
                    (remaining - given).max(0)
                } else {
                    ((remaining as i64 * fr_weight[c] as i64) / fr_total as i64) as i32
                };
                col_widths[c] = share.max(0);
                given += share;
            }
        }
        let total_tracks: i32 = col_widths.iter().sum();
        let leftover = (width - gap_total - total_tracks).max(0);
        let (start_offset, extra_gap) = if fr_total > 0 {
            (0, 0)
        } else {
            justify_offsets(container.justify_content, leftover, column_count)
        };

        // 2. Measure every item in its column; row heights are the tallest item
        //    unless `grid-template-rows` declares the track.
        let row_count = placements
            .iter()
            .map(|cell| cell.row + cell.row_span)
            .max()
            .unwrap_or(1)
            .max(container.grid_areas.rows())
            .max(1);
        let mut item_widths: Vec<i32> = vec![0; items.len()];
        let mut item_heights: Vec<i32> = vec![0; items.len()];
        let mut row_heights: Vec<i32> = vec![0; row_count];
        for (i, item) in items.iter().enumerate() {
            let cell_index = &placements[i];
            let style = &item.style;
            let cell: i32 = (cell_index.column..cell_index.column + cell_index.column_span)
                .map(|c| col_widths.get(c).copied().unwrap_or(0))
                .sum::<i32>()
                + column_gap * (cell_index.column_span as i32 - 1).max(0);
            let margins = resolve_edges(style.margin, style.margin_percent, cell);
            let outer_fixed = margins.left
                + margins.right
                + style.border.left
                + style.border.right
                + style.padding.left
                + style.padding.right;
            let fit = (cell - outer_fixed).max(0);
            let justify = style.justify_self.unwrap_or(container.justify_items);
            let mut content = match &item.source {
                FlexSource::Text(text) if justify != JustifyItems::Stretch => {
                    collapsed_text_width(text, style.font_scale, style.font_family_css.as_str()).min(fit)
                }
                FlexSource::Text(_) => fit,
                FlexSource::Element(element, chain)
                    if justify != JustifyItems::Stretch && style.width.is_none() =>
                {
                    self.intrinsic_content_width(element, style, chain, cell)
                        .min(fit)
                }
                FlexSource::Element(..) => match style.width {
                    Some(declared) => resolve_length(declared, cell).min(fit),
                    None => fit,
                },
            };
            content = self.clamp_flex_width(style, content, cell).min(fit);
            item_widths[i] = content;
            let mut sized = *style;
            sized.width = Some(Length::Px(content));
            let height = match &item.source {
                FlexSource::Text(text) => {
                    let mut scratch = Vec::new();
                    layout_inline(
                        &[InlineItem::Text(
                            apply_text_transform(text, sized.text_transform),
                            sized.color,
                            sized.font_scale,
                            None,
                            sized.text_decoration,
                            sized.white_space,
                            line_height_px(&sized),
                            sized.word_break,
                            sized.visibility == Visibility::Visible,
                            sized.font_family_css,
                        )],
                        0,
                        0,
                        content.max(1),
                        sized.text_align,
                        sized.direction,
                        sized.unicode_bidi,
                        LineTextStyle::from_style(&sized),
                        &[],
                        None,
                        0,
                        &self.recorder,
                        &mut scratch,
                    )
                }
                FlexSource::Element(element, _) => {
                    let next = item.ancestors_with(element);
                    let mut scratch = Vec::new();
                    self.layout_block(element, &sized, &next, 0, 0, cell, &mut scratch)
                }
            };
            item_heights[i] = height;
            if cell_index.row_span == 1 {
                if let Some(row) = row_heights.get_mut(cell_index.row) {
                    *row = (*row).max(height);
                }
            }
        }
        for (r, track) in container.grid_rows.tracks().iter().enumerate().take(row_count) {
            match track {
                GridTrack::Px(px) => row_heights[r] = (*px).max(0),
                GridTrack::Percent(pct) => {
                    let basis = container.height.unwrap_or(0).max(0);
                    if basis > 0 {
                        row_heights[r] = ((basis as i64 * *pct as i64) / 100).max(0) as i32;
                    }
                }
                _ => {}
            }
        }
        for (i, cell) in placements.iter().enumerate() {
            if cell.row_span <= 1 {
                continue;
            }
            let span_total: i32 = (cell.row..cell.row + cell.row_span)
                .map(|r| row_heights.get(r).copied().unwrap_or(0))
                .sum::<i32>()
                + row_gap * (cell.row_span as i32 - 1);
            if item_heights[i] > span_total {
                let deficit = item_heights[i] - span_total;
                if let Some(last) = row_heights.get_mut(cell.row + cell.row_span - 1) {
                    *last += deficit;
                }
            }
        }

        // 3. Place and paint each item in its row-major cell.
        let mut col_offsets: Vec<i32> = Vec::with_capacity(column_count);
        let mut cursor = x + start_offset;
        for c in 0..column_count {
            col_offsets.push(cursor);
            cursor += col_widths[c] + column_gap + extra_gap;
        }
        let mut row_offsets: Vec<i32> = Vec::with_capacity(row_count);
        let mut cursor = y;
        for r in 0..row_count {
            row_offsets.push(cursor);
            cursor += row_heights[r] + row_gap;
        }
        let total_height = (cursor - y - row_gap).max(0);
        for (i, item) in items.iter().enumerate() {
            let cell_index = &placements[i];
            let cell_x = col_offsets[cell_index.column];
            let cell_y = row_offsets[cell_index.row];
            let cell_w: i32 = (cell_index.column..cell_index.column + cell_index.column_span)
                .map(|c| col_widths.get(c).copied().unwrap_or(0))
                .sum::<i32>()
                + column_gap * (cell_index.column_span as i32 - 1).max(0);
            let cell_h: i32 = (cell_index.row..cell_index.row + cell_index.row_span)
                .map(|r| row_heights.get(r).copied().unwrap_or(0))
                .sum::<i32>()
                + row_gap * (cell_index.row_span as i32 - 1).max(0);
            let item_h = item_heights[i];
            let align = item.style.align_self.unwrap_or(container.align_items);
            let stretched = align == AlignItems::Stretch
                && item.is_element()
                && item.style.height.is_none()
                && item.style.height_percent.is_none()
                && item.style.height_calc.is_none();
            let mut sized = item.style;
            sized.width = Some(Length::Px(item_widths[i]));
            let justify = item.style.justify_self.unwrap_or(container.justify_items);
            let used_width = item_widths[i] + outer_horizontal(&item.style, cell_w);
            let x_pos = match justify {
                JustifyItems::Start | JustifyItems::Stretch => cell_x,
                JustifyItems::Center => cell_x + (cell_w - used_width) / 2,
                JustifyItems::End => cell_x + cell_w - used_width,
            };
            let y_pos = match align {
                AlignItems::Stretch if stretched => {
                    let target = (cell_h - outer_vertical(&item.style, cell_w)).max(0);
                    sized.height = Some(target);
                    cell_y
                }
                AlignItems::Stretch | AlignItems::FlexStart => cell_y,
                AlignItems::FlexEnd => cell_y + cell_h - item_h,
                AlignItems::Center => cell_y + (cell_h - item_h) / 2,
            };
            match &item.source {
                FlexSource::Text(text) => {
                    let mut scratch = Vec::new();
                    layout_inline(
                        &[InlineItem::Text(
                            apply_text_transform(text, item.style.text_transform),
                            item.style.color,
                            item.style.font_scale,
                            None,
                            item.style.text_decoration,
                            item.style.white_space,
                            line_height_px(&item.style),
                            item.style.word_break,
                            item.style.visibility == Visibility::Visible,
                            item.style.font_family_css,
                        )],
                        x_pos,
                        y_pos,
                        item_widths[i].max(1),
                        item.style.text_align,
                        item.style.direction,
                        item.style.unicode_bidi,
                        LineTextStyle::from_style(&item.style),
                        &[],
                        None,
                        0,
                        &self.recorder,
                        &mut scratch,
                    );
                    out.extend(scratch);
                }
                FlexSource::Element(element, _) => {
                    let next = item.ancestors_with(element);
                    self.layout_block(element, &sized, &next, x_pos, y_pos, cell_w, out);
                }
            }
        }
        total_height
    }

    fn layout_flex_children<'tree>(
        &mut self,
        children: &'tree [HtmlNode],
        x: i32,
        y: i32,
        width: i32,
        container: &ComputedStyle,
        ancestors: &[&'tree Element],
        out: &mut Vec<Node>,
    ) -> i32 {
        let mut items: Vec<FlexItem<'tree>> = Vec::new();
        self.collect_flow_items(children, ancestors, container, &mut items);
        if items.is_empty() {
            return 0;
        }
        // `order` sorts items ascending, keeping source order for ties.
        items.sort_by_key(|item| item.style.order);
        match container.flex_direction {
            FlexDirection::Row | FlexDirection::RowReverse => {
                self.layout_flex_row(children, &items, x, y, width, container, ancestors, out)
            }
            FlexDirection::Column | FlexDirection::ColumnReverse => {
                self.layout_flex_column(children, &items, x, y, width, container, ancestors, out)
            }
        }
    }

    fn clamp_flex_width(&self, style: &ComputedStyle, mut content: i32, basis: i32) -> i32 {
        if let Some(min_width) = style.min_width {
            content = content.max(resolve_length(min_width, basis));
        }
        if let Some(max_width) = style.max_width {
            content = content.min(resolve_length(max_width, basis));
        }
        content.max(0)
    }

    /// The max-content content width of an element (no wrapping), used to size
    /// flex items that have no explicit width or flex-basis.
    fn intrinsic_content_width(
        &self,
        element: &Element,
        style: &ComputedStyle,
        ancestors: &[&Element],
        basis: i32,
    ) -> i32 {
        if let Some(width) = style.width {
            return resolve_length(width, basis);
        }
        // A replaced element sized only by height keeps its intrinsic aspect
        // ratio (`width: auto` on an icon with a CSS height). Without this the
        // UA 16px default width squashed the title-bar icon.
        if matches!(
            element.tag.as_str(),
            "img" | "canvas" | "video" | "iframe" | "embed" | "object" | "svg"
        ) {
            let (default_width, default_height) = if element.tag == "img" {
                (16, 16)
            } else {
                (300, 150)
            };
            let (intrinsic_width, intrinsic_height) = style
                .replaced_intrinsic_size
                .unwrap_or((default_width, default_height));
            if let Some(height) = style.height {
                if intrinsic_width > 0 && intrinsic_height > 0 {
                    return ((height as i64 * intrinsic_width as i64) / intrinsic_height as i64)
                        .max(1) as i32;
                }
            }
            return intrinsic_width;
        }
        if element.tag == "input" || element.tag == "select" || element.tag == "textarea" {
            let label = control_label(element)
                .filter(|label| !label.is_empty())
                .or_else(|| control_placeholder(element));
            return label
                .map(|label| collapsed_text_width(&label, style.font_scale, style.font_family_css.as_str()))
                .unwrap_or(0);
        }
        let mut next = ancestors.to_vec();
        next.push(element);
        // A row flex container lays its items out side by side, so its
        // max-content width is the sum of the items, not the widest one.
        let flex_row = style.display == Display::Flex
            && matches!(style.flex_direction, FlexDirection::Row | FlexDirection::RowReverse);
        let gap = style.column_gap.max(0);
        let mut row_total = 0i32;
        let mut row_items = 0i32;
        let mut line = 0i32;
        let mut max_line = 0i32;
        for child in &element.children {
            match child {
                HtmlNode::Text(text) => {
                    if flex_row {
                        if text.trim().is_empty() {
                            continue;
                        }
                        if row_items > 0 {
                            row_total += gap;
                        }
                        row_total += collapsed_text_width(text, style.font_scale, style.font_family_css.as_str());
                        row_items += 1;
                    } else {
                        line += collapsed_text_width(text, style.font_scale, style.font_family_css.as_str());
                    }
                }
                HtmlNode::Element(child_element) => {
                    let child_style = self.style_for(child_element, &next, style);
                    if child_style.display == Display::None {
                        continue;
                    }
                    let inner = self.intrinsic_content_width(
                        child_element,
                        &child_style,
                        &next,
                        basis,
                    );
                    let outer = inner + outer_horizontal(&child_style, basis);
                    if flex_row {
                        if row_items > 0 {
                            row_total += gap;
                        }
                        row_total += outer;
                        row_items += 1;
                    } else if child_style.display == Display::Inline {
                        line += outer;
                    } else {
                        max_line = max_line.max(line);
                        line = 0;
                        max_line = max_line.max(outer);
                    }
                }
            }
        }
        if flex_row {
            return row_total;
        }
        max_line.max(line)
    }

    /// Lay out a row container: one line when `flex-wrap: nowrap`, otherwise
    /// items are packed greedily into lines that fit the container width and
    /// each line is laid out with the single-line algorithm. `wrap-reverse`
    /// stacks the lines from the bottom up.
    fn layout_flex_row<'tree>(
        &mut self,
        children: &'tree [HtmlNode],
        items: &[FlexItem<'tree>],
        x: i32,
        y: i32,
        width: i32,
        container: &ComputedStyle,
        ancestors: &[&'tree Element],
        out: &mut Vec<Node>,
    ) -> i32 {
        if container.flex_wrap == FlexWrap::NoWrap {
            let all: Vec<&FlexItem> = items.iter().collect();
            return self.layout_flex_line(
                children,
                &all,
                x,
                y,
                width,
                container,
                ancestors,
                out,
            );
        }
        let width = width.max(0);
        let gap = container.column_gap.max(0);
        let row_gap = container.row_gap.max(0);

        // 1. Preferred outer widths, the same main sizes the single-line pass
        // starts from before grow/shrink.
        let mut outer: Vec<i32> = Vec::with_capacity(items.len());
        for item in items {
            let style = &item.style;
            let preferred = match (&item.source, style.flex_basis, style.width) {
                (FlexSource::Text(text), _, _) => collapsed_text_width(text, style.font_scale, style.font_family_css.as_str()),
                (FlexSource::Element(..), Some(basis), _) => resolve_length(basis, width),
                (FlexSource::Element(..), None, Some(explicit)) => resolve_length(explicit, width),
                (FlexSource::Element(element, chain), None, None) => {
                    self.intrinsic_content_width(element, style, chain, width)
                }
            };
            let content = self.clamp_flex_width(style, preferred, width);
            outer.push(content + outer_horizontal(style, width));
        }

        // 2. Greedy packing: an item that alone exceeds the width gets a line.
        let mut lines: Vec<Vec<usize>> = Vec::new();
        let mut current: Vec<usize> = Vec::new();
        let mut used = 0i32;
        for (i, item_outer) in outer.iter().enumerate() {
            let add = if current.is_empty() {
                *item_outer
            } else {
                gap + *item_outer
            };
            if !current.is_empty() && used + add > width {
                lines.push(std::mem::take(&mut current));
                used = 0;
            }
            let first = current.is_empty();
            current.push(i);
            used += if first { *item_outer } else { gap + *item_outer };
        }
        if !current.is_empty() {
            lines.push(current);
        }

        // 3. Each line keeps its own cross size (a declared container height
        // does not stretch individual wrapped lines).
        let line_container = ComputedStyle {
            height: None,
            ..*container
        };
        let mut cross_sizes: Vec<i32> = Vec::with_capacity(lines.len());
        for line in &lines {
            let refs: Vec<&FlexItem> = line.iter().map(|index| &items[*index]).collect();
            let mut scratch = Vec::new();
            let cross = self.layout_flex_line(
                children,
                &refs,
                x,
                0,
                width,
                &line_container,
                ancestors,
                &mut scratch,
            );
            cross_sizes.push(cross);
        }
        let reverse_lines = container.flex_wrap == FlexWrap::WrapReverse;
        let total = cross_sizes.iter().sum::<i32>()
            + row_gap.saturating_mul((lines.len() as i32 - 1).max(0));
        let free = container.height.unwrap_or(0).saturating_sub(total).max(0);
        let (start_offset, extra_gap) =
            justify_offsets(container.align_content, free, lines.len());
        let mut offsets = vec![0i32; lines.len()];
        let mut cursor = y + start_offset;
        if reverse_lines {
            for line in (0..lines.len()).rev() {
                offsets[line] = cursor;
                cursor += cross_sizes[line] + row_gap + extra_gap;
            }
        } else {
            for line in 0..lines.len() {
                offsets[line] = cursor;
                cursor += cross_sizes[line] + row_gap + extra_gap;
            }
        }
        for (line, indices) in lines.iter().enumerate() {
            let refs: Vec<&FlexItem> = indices.iter().map(|index| &items[*index]).collect();
            self.layout_flex_line(
                children,
                &refs,
                x,
                offsets[line],
                width,
                &line_container,
                ancestors,
                out,
            );
        }
        total
    }

    /// Lay out one single-line row flex container (`items` in DOM order);
    /// returns the line's cross size.
    fn layout_flex_line<'tree>(
        &mut self,
        _children: &'tree [HtmlNode],
        items: &[&FlexItem<'tree>],
        x: i32,
        y: i32,
        width: i32,
        container: &ComputedStyle,
        _ancestors: &[&'tree Element],
        out: &mut Vec<Node>,
    ) -> i32 {
        let reverse = container.flex_direction == FlexDirection::RowReverse;
        let count = items.len();
        let gap = container.column_gap.max(0);
        let width = width.max(0);

        // 1. Preferred content widths (flex-basis, explicit width, or max-content).
        let mut content: Vec<i32> = Vec::with_capacity(count);
        for item in items {
            let style = &item.style;
            let preferred = match (&item.source, style.flex_basis, style.width) {
                (FlexSource::Text(text), _, _) => collapsed_text_width(text, style.font_scale, style.font_family_css.as_str()),
                (FlexSource::Element(..), Some(basis), _) => resolve_length(basis, width),
                (FlexSource::Element(..), None, Some(explicit)) => {
                    resolve_length(explicit, width)
                }
                (FlexSource::Element(element, chain), None, None) => {
                    self.intrinsic_content_width(element, style, chain, width)
                }
            };
            content.push(self.clamp_flex_width(style, preferred, width));
        }

        // 2. Grow/shrink on the main axis.
        let gap_total = gap.saturating_mul((count as i32 - 1).max(0));
        let outer_width = |index: usize, content: &[i32]| {
            content[index] + outer_horizontal(&items[index].style, width)
        };
        let mut sum_outer: i32 = (0..count).map(|i| outer_width(i, &content)).sum();
        let free = width - gap_total - sum_outer;
        if free > 0 {
            let total_grow: i32 = items.iter().map(|item| item.style.flex_grow.max(0)).sum();
            if total_grow > 0 {
                for (i, item) in items.iter().enumerate() {
                    let grow = item.style.flex_grow.max(0);
                    if grow > 0 {
                        let share = ((free as i64) * (grow as i64) / (total_grow as i64)) as i32;
                        content[i] += share;
                    }
                }
            }
        } else if free < 0 {
            let overflow = -free;
            let total_weight: i64 = (0..count)
                .map(|i| {
                    let shrink = items[i].style.flex_shrink.max(0) as i64;
                    shrink * outer_width(i, &content) as i64
                })
                .sum();
            if total_weight > 0 {
                for (i, item) in items.iter().enumerate() {
                    let shrink = item.style.flex_shrink.max(0) as i64;
                    if shrink > 0 {
                        let weight = shrink * outer_width(i, &content) as i64;
                        let cut = ((overflow as i64) * weight / total_weight) as i32;
                        content[i] = (content[i] - cut).max(0);
                    }
                }
            }
        }
        sum_outer = (0..count).map(|i| outer_width(i, &content)).sum();
        let remaining = (width - gap_total - sum_outer).max(0);
        let (start_offset, extra_gap) =
            justify_offsets(container.justify_content, remaining, count);

        // 3. Measure each item and record its main-axis position.
        let mut heights: Vec<i32> = Vec::with_capacity(count);
        let mut positions: Vec<i32> = Vec::with_capacity(count);
        let mut cursor = x + start_offset;
        for (i, item) in items.iter().enumerate() {
            let outer = content[i] + outer_horizontal(&item.style, width);
            positions.push(cursor);
            cursor += outer + gap + extra_gap;
            let mut sized = item.style;
            sized.width = Some(Length::Px(content[i]));
            let height = match &item.source {
                FlexSource::Text(text) => {
                    let mut scratch = Vec::new();
                    layout_inline(
                        &[InlineItem::Text(
                            apply_text_transform(text, sized.text_transform),
                            sized.color,
                            sized.font_scale,
                            None,
                            sized.text_decoration,
                            sized.white_space,
                            line_height_px(&sized),
                            sized.word_break,
                            sized.visibility == Visibility::Visible,
                            sized.font_family_css,
                        )],
                        0,
                        0,
                        content[i].max(1),
                        sized.text_align,
                        sized.direction,
                        sized.unicode_bidi,
                        LineTextStyle::from_style(&sized),
                        &[],
                        None,
                        0,
                        &self.recorder,
                        &mut scratch,
                    )
                }
                FlexSource::Element(element, _) => {
                    let next = item.ancestors_with(element);
                    let mut scratch = Vec::new();
                    self.layout_block(
                        element,
                        &sized,
                        &next,
                        0,
                        0,
                        width,
                        &mut scratch,
                    )
                }
            };
            heights.push(height);
        }
        let natural_cross = heights.iter().copied().max().unwrap_or(0);
        let cross = container.height.unwrap_or(natural_cross);

        if reverse {
            for i in 0..count {
                let outer = content[i] + outer_horizontal(&items[i].style, width);
                let offset = positions[i] - x;
                positions[i] = x + width - offset - outer;
            }
        }

        // 4. Place each item on the cross axis and paint it.
        for (i, item) in items.iter().enumerate() {
            let mut sized = item.style;
            sized.width = Some(Length::Px(content[i]));
            let align = item.style.align_self.unwrap_or(container.align_items);
            let stretched = align == AlignItems::Stretch
                && item.is_element()
                && item.style.height.is_none()
                && item.style.height_percent.is_none()
                && item.style.height_calc.is_none();
            if stretched {
                let target = (cross - outer_vertical(&item.style, width)).max(0);
                sized.height = Some(target);
            }
            let height = if stretched { cross } else { heights[i] };
            let y_pos = match align {
                AlignItems::Stretch | AlignItems::FlexStart => y,
                AlignItems::FlexEnd => y + cross - height,
                AlignItems::Center => y + (cross - height) / 2,
            };
            match &item.source {
                FlexSource::Text(text) => {
                    {
                        let mut scratch = Vec::new();
                        layout_inline(
                            &[InlineItem::Text(
                                apply_text_transform(text, item.style.text_transform),
                                item.style.color,
                                item.style.font_scale,
                                None,
                                item.style.text_decoration,
                                item.style.white_space,
                                line_height_px(&item.style),
                                item.style.word_break,
                                item.style.visibility == Visibility::Visible,
                                item.style.font_family_css,
                            )],
                            positions[i],
                            y_pos,
                            content[i].max(1),
                            item.style.text_align,
                            item.style.direction,
                            item.style.unicode_bidi,
                            LineTextStyle::from_style(&item.style),
                            &[],
                            None,
                            0,
                            &self.recorder,
                            &mut scratch,
                        );
                        out.extend(scratch);
                    }
                }
                FlexSource::Element(element, _) => {
                    let next = item.ancestors_with(element);
                    self.layout_block(element, &sized, &next, positions[i], y_pos, width, out);
                }
            }
        }
        cross
    }

    fn layout_flex_column<'tree>(
        &mut self,
        _children: &'tree [HtmlNode],
        items: &[FlexItem<'tree>],
        x: i32,
        y: i32,
        width: i32,
        container: &ComputedStyle,
        _ancestors: &[&'tree Element],
        out: &mut Vec<Node>,
    ) -> i32 {
        let reverse = container.flex_direction == FlexDirection::ColumnReverse;
        let count = items.len();
        let gap = container.row_gap.max(0);
        let width = width.max(0);

        // 1. Cross-axis (width) sizes: stretch fills the container unless the
        // item has an explicit width; otherwise use its max-content width.
        let mut content_w: Vec<i32> = Vec::with_capacity(count);
        for item in items {
            let style = &item.style;
            let align = style.align_self.unwrap_or(container.align_items);
            let w = match &item.source {
                FlexSource::Text(text) => collapsed_text_width(text, style.font_scale, style.font_family_css.as_str()),
                FlexSource::Element(element, chain) => {
                    if let Some(explicit) = style.width {
                        resolve_length(explicit, width)
                    } else if align == AlignItems::Stretch {
                        (width - outer_horizontal(style, width)).max(0)
                    } else {
                        self.intrinsic_content_width(element, style, chain, width)
                    }
                }
            };
            content_w.push(self.clamp_flex_width(style, w, width));
        }

        // 2. Measure natural outer heights.
        let mut sized: Vec<ComputedStyle> = Vec::with_capacity(count);
        let mut heights: Vec<i32> = Vec::with_capacity(count);
        for (i, item) in items.iter().enumerate() {
            let mut item_style = item.style;
            item_style.width = Some(Length::Px(content_w[i]));
            let height = match &item.source {
                FlexSource::Text(text) => {
                    let mut scratch = Vec::new();
                    layout_inline(
                        &[InlineItem::Text(
                            apply_text_transform(text, item_style.text_transform),
                            item_style.color,
                            item_style.font_scale,
                            None,
                            item_style.text_decoration,
                            item_style.white_space,
                            line_height_px(&item_style),
                            item_style.word_break,
                            item_style.visibility == Visibility::Visible,
                            item_style.font_family_css,
                        )],
                        0,
                        0,
                        content_w[i].max(1),
                        item_style.text_align,
                        item_style.direction,
                        item_style.unicode_bidi,
                        LineTextStyle::from_style(&item_style),
                        &[],
                        None,
                        0,
                        &self.recorder,
                        &mut scratch,
                    )
                }
                FlexSource::Element(element, _) => {
                    let next = item.ancestors_with(element);
                    let mut scratch = Vec::new();
                    self.layout_block(
                        element,
                        &item_style,
                        &next,
                        0,
                        0,
                        width,
                        &mut scratch,
                    )
                }
            };
            sized.push(item_style);
            heights.push(height);
        }

        // 3. Main-axis (height) grow/shrink against a definite container height.
        let gap_total = gap.saturating_mul((count as i32 - 1).max(0));
        if let Some(available) = container.height {
            let sum_heights: i32 = heights.iter().sum();
            let free = available - gap_total - sum_heights;
            if free > 0 {
                let total_grow: i32 = items.iter().map(|item| item.style.flex_grow.max(0)).sum();
                if total_grow > 0 {
                    for (i, item) in items.iter().enumerate() {
                        if !item.is_element() {
                            continue;
                        }
                        let grow = item.style.flex_grow.max(0);
                        if grow > 0 {
                            let share =
                                ((free as i64) * (grow as i64) / (total_grow as i64)) as i32;
                            let base = item
                                .style
                                .height
                                .unwrap_or_else(|| (heights[i] - outer_vertical(&item.style, width)).max(0));
                            sized[i].height = Some(base + share);
                            heights[i] += share;
                        }
                    }
                }
            } else if free < 0 {
                let overflow = -free;
                let total_weight: i64 = items
                    .iter()
                    .enumerate()
                    .filter(|(i, _)| items[*i].is_element())
                    .map(|(i, item)| item.style.flex_shrink.max(0) as i64 * heights[i] as i64)
                    .sum();
                if total_weight > 0 {
                    for (i, item) in items.iter().enumerate() {
                        if !item.is_element() {
                            continue;
                        }
                        let shrink = item.style.flex_shrink.max(0) as i64;
                        if shrink > 0 {
                            let weight = shrink * heights[i] as i64;
                            let cut = ((overflow as i64) * weight / total_weight) as i32;
                            let minimum = outer_vertical(&item.style, width);
                            let new_outer = (heights[i] - cut).max(minimum);
                            let new_content = (new_outer - minimum).max(0);
                            sized[i].height = Some(new_content);
                            heights[i] = new_outer;
                        }
                    }
                }
            }
        }

        let sum_heights: i32 = heights.iter().sum();
        let total_span = sum_heights + gap_total;
        let (main_span, free) = match container.height {
            Some(available) => {
                let free = (available - total_span).max(0);
                (available, free)
            }
            None => (total_span, 0),
        };
        let (start_offset, extra_gap) = if container.height.is_some() {
            justify_offsets(container.justify_content, free, count)
        } else {
            (0, 0)
        };

        let mut positions: Vec<i32> = Vec::with_capacity(count);
        let mut cursor = y + start_offset;
        for height in &heights {
            positions.push(cursor);
            cursor += height + gap + extra_gap;
        }
        if reverse {
            for i in 0..count {
                let offset = positions[i] - y;
                positions[i] = y + main_span - offset - heights[i];
            }
        }

        // 4. Cross-axis placement and painting.
        for (i, item) in items.iter().enumerate() {
            let outer_w = content_w[i] + outer_horizontal(&item.style, width);
            let align = item.style.align_self.unwrap_or(container.align_items);
            let x_pos = match align {
                AlignItems::Stretch | AlignItems::FlexStart => x,
                AlignItems::Center => x + (width - outer_w) / 2,
                AlignItems::FlexEnd => x + width - outer_w,
            };
            match &item.source {
                FlexSource::Text(text) => {
                    let mut scratch = Vec::new();
                    layout_inline(
                        &[InlineItem::Text(
                            apply_text_transform(text, item.style.text_transform),
                            item.style.color,
                            item.style.font_scale,
                            None,
                            item.style.text_decoration,
                            item.style.white_space,
                            line_height_px(&item.style),
                            item.style.word_break,
                            item.style.visibility == Visibility::Visible,
                            item.style.font_family_css,
                        )],
                        x_pos,
                        positions[i],
                        content_w[i].max(1),
                        item.style.text_align,
                        item.style.direction,
                        item.style.unicode_bidi,
                        LineTextStyle::from_style(&item.style),
                        &[],
                        None,
                        0,
                        &self.recorder,
                        &mut scratch,
                    );
                    out.extend(scratch);
                }
                FlexSource::Element(element, _) => {
                    let next = item.ancestors_with(element);
                    self.layout_block(element, &sized[i], &next, x_pos, positions[i], width, out);
                }
            }
        }
        main_span
    }

    fn collect_inline(
        &mut self,
        element: &Element,
        ancestors: &[&Element],
        style: &ComputedStyle,
        out: &mut Vec<InlineItem>,
        spans: &mut Vec<InlineSpan>,
        parent: Option<usize>,
        basis: i32,
    ) {
        let in_svg = ancestors
            .iter()
            .any(|ancestor| ancestor.tag.eq_ignore_ascii_case("svg"));
        if element.tag == "br" {
            let key = if in_svg { 0 } else { element as *const Element as usize };
            out.push(InlineItem::Break(key));
            return;
        }
        let span = spans.len();
        let (offset_x, offset_y) = if matches!(style.position, Position::Relative | Position::Sticky) {
            relative_offset(style, basis)
        } else {
            (0, 0)
        };
        spans.push(InlineSpan {
            key: if in_svg { 0 } else { element as *const Element as usize },
            line_height: line_height_px(style),
            background: style.background,
            border: style.border,
            border_color: style.border_color,
            border_style: style.border_style,
            padding: resolve_edges(style.padding, style.padding_percent, basis),
            color: style.color,
            visible: style.visibility == Visibility::Visible,
            parent,
            offset_x,
            offset_y,
        });
        let mut next = ancestors.to_vec();
        next.push(element);
        let before_children = out.len();
        for child in &element.children {
            match child {
                HtmlNode::Text(text) => out.push(InlineItem::Text(
                    styled_inline_text(text, style),
                    style.color,
                    style.font_scale,
                    Some(span),
                    style.text_decoration,
                    style.white_space,
                    line_height_px(style),
                    style.word_break,
                    style.visibility == Visibility::Visible,
                    style.font_family_css,
                )),
                HtmlNode::Element(child_element) => {
                    let child_style = self.style_for(child_element, &next, style);
                    if child_style.display == Display::None {
                        continue;
                    }
                    if child_style.display == Display::InlineBlock {
                        let mut atomic = self.inline_block_atomic(
                            child_element,
                            &next,
                            &child_style,
                            basis,
                        );
                        atomic.span = Some(span);
                        out.push(InlineItem::Atomic(atomic));
                        continue;
                    }
                    self.collect_inline(
                        child_element,
                        &next,
                        &child_style,
                        out,
                        spans,
                        Some(span),
                        basis,
                    );
                }
            }
        }
        // An empty inline element still has an inline box of its own (a
        // zero-width line-height box at the caret); record where it sits.
        // SVG child elements are boxed by the SVG walk instead.
        let has_content = element.children.iter().any(|child| match child {
            HtmlNode::Text(text) => !text.trim().is_empty(),
            HtmlNode::Element(_) => true,
        });
        if !has_content && !in_svg {
            out.push(InlineItem::Spacer(span));
        }
    }
}

/// True when an inline run carries visible content: non-whitespace text, a
/// forced break or another item. A whitespace-only run between block boxes
/// must not create an empty line box (job 00000468: leading newlines in the
/// Manager template pushed html/body/#desk down 8px each).
fn inline_run_has_content(items: &[InlineItem]) -> bool {
    items.iter().any(|item| match item {
        InlineItem::Text(text, ..) => !text.trim().is_empty(),
        InlineItem::Spacer(_) => false,
        _ => true,
    })
}

enum InlineItem {
    Text(
        String,
        Color,
        i32,
        Option<usize>,
        TextDecoration,
        WhiteSpace,
        i32,
        WordBreak,
        bool,
        ContentString,
    ),
    Break(usize),
    /// An empty inline element's position on the line (zero-width box).
    Spacer(usize),
    Atomic(InlineAtomic),
}

/// One `inline-block` fragment laid out at the origin and offset onto its line.
struct InlineAtomic {
    width: i32,
    height: i32,
    vertical_align: VerticalAlign,
    nodes: Vec<Node>,
    boxes: Vec<(usize, Rect)>,
    span: Option<usize>,
}

struct InlineSpan {
    /// Element pointer key for the inline element's own box (job 00001449).
    key: usize,
    /// Line height the empty inline element (or a `br`) boxes with.
    line_height: i32,
    background: Option<Color>,
    border: Edges,
    border_color: Option<Color>,
    border_style: BorderStyle,
    padding: Edges,
    color: Color,
    visible: bool,
    parent: Option<usize>,
    offset_x: i32,
    offset_y: i32,
}

#[derive(Clone)]
struct Piece {
    text: String,
    color: Color,
    scale: i32,
    width: i32,
    span: Option<usize>,
    decoration: TextDecoration,
    vertical_align: VerticalAlign,
    /// The CSS `font-family` list this piece is measured and painted with.
    font_family: ContentString,
    /// The inline-block fragment's outer height (0 for a text piece).
    height: i32,
    /// Resolved `line-height` override in pixels (0 = natural line box).
    line_height: i32,
    /// Scene nodes for an atomic inline-block piece.
    nodes: Option<Vec<Node>>,
    /// Whether the text paints (`visibility: hidden` keeps its width).
    visible: bool,
    /// Element boxes recorded for an atomic inline-block fragment (shifted onto
    /// the line when placed).
    boxes: Option<Vec<(usize, Rect)>>,
}

/// Reorder one line's pieces into visual order for CSS `direction` and
/// `unicode-bidi`. Text pieces contribute their characters; an atomic
/// inline-block contributes one object-replacement placeholder so neutrals
/// and numbers resolve around it.
fn reorder_bidi(pieces: Vec<Piece>, base: Direction, unicode_bidi: UnicodeBidi) -> Vec<Piece> {
    struct LogicalChar {
        piece: usize,
        byte: usize,
        start: usize,
        len: usize,
        atomic: bool,
        control: bool,
    }
    let mut logical = String::new();
    let mut chars: Vec<LogicalChar> = Vec::new();
    for (index, piece) in pieces.iter().enumerate() {
        if piece.nodes.is_some() {
            let byte = logical.len();
            logical.push('\u{fffc}');
            chars.push(LogicalChar {
                piece: index,
                byte,
                start: 0,
                len: '\u{fffc}'.len_utf8(),
                atomic: true,
                control: false,
            });
        } else {
            let mut start = 0;
            for ch in piece.text.chars() {
                let len = ch.len_utf8();
                chars.push(LogicalChar {
                    piece: index,
                    byte: logical.len(),
                    start,
                    len,
                    atomic: false,
                    control: matches!(ch, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'),
                });
                logical.push(ch);
                start += len;
            }
        }
    }
    if logical.is_empty() {
        return pieces;
    }
    let runs = bidi::visual_runs_with(&logical, base, unicode_bidi);
    let mut order: Vec<usize> = Vec::with_capacity(chars.len());
    let mut placed = vec![false; chars.len()];
    for run in runs {
        let mut run_indices: Vec<usize> = Vec::new();
        for (index, ch) in chars.iter().enumerate() {
            if ch.byte >= run.start && ch.byte + ch.len <= run.end {
                run_indices.push(index);
            }
        }
        if run.reversed {
            run_indices.reverse();
        }
        for index in run_indices {
            if !placed[index] {
                placed[index] = true;
                order.push(index);
            }
        }
    }
    for (index, ch) in chars.iter().enumerate() {
        if !placed[index] && !ch.control {
            order.push(index);
        }
    }
    let mut out: Vec<Piece> = Vec::new();
    let mut sources: Vec<usize> = Vec::new();
    let mut atomic_done = vec![false; pieces.len()];
    for index in order {
        let ch = &chars[index];
        if ch.atomic {
            if !atomic_done[ch.piece] {
                atomic_done[ch.piece] = true;
                out.push(pieces[ch.piece].clone());
                sources.push(ch.piece);
            }
            continue;
        }
        let text = pieces[ch.piece].text[ch.start..ch.start + ch.len].to_string();
        if let (Some(last), Some(last_source)) = (out.last_mut(), sources.last().copied()) {
            if last_source == ch.piece && last.nodes.is_none() {
                last.text.push_str(&text);
                continue;
            }
        }
        let mut piece = pieces[ch.piece].clone();
        piece.text = text;
        out.push(piece);
        sources.push(ch.piece);
    }
    for (index, piece) in out.iter_mut().enumerate() {
        if piece.nodes.is_none() {
            let source = sources[index];
            if piece.text != pieces[source].text {
                piece.width = text::engine_for(piece.font_family.as_str()).width(&piece.text, piece.scale);
            }
        }
    }
    out
}

#[derive(Clone, Copy, Default)]
struct LineTextStyle {
    text_shadow: Option<TextShadow>,
    word_spacing: i32,
    letter_spacing: i32,
    bold: bool,
    font_family: ContentString,
}

impl LineTextStyle {
    fn from_style(style: &ComputedStyle) -> LineTextStyle {
        LineTextStyle {
            text_shadow: style.text_shadow,
            word_spacing: style.word_spacing,
            letter_spacing: style.letter_spacing,
            bold: style.font_weight >= 600,
            font_family: style.font_family_css,
        }
    }
}

struct LineState {
    pieces: Vec<Piece>,
    width: i32,
    max_scale: i32,
    pending_space: bool,
    pending_span: Option<usize>,
    pending_decoration: Option<TextDecoration>,
    pending_line_height: i32,
    pending_visible: Option<bool>,
    text_style: LineTextStyle,
}

impl LineState {
    fn new() -> LineState {
        LineState {
            pieces: Vec::new(),
            width: 0,
            max_scale: 1,
            pending_space: false,
            pending_span: None,
            pending_decoration: None,
            pending_line_height: 0,
            pending_visible: None,
            text_style: LineTextStyle::default(),
        }
    }

    fn take_line(&mut self) -> LineState {
        let mut fresh = LineState::new();
        fresh.text_style = self.text_style;
        std::mem::replace(self, fresh)
    }

    fn push_word(
        &mut self,
        word: String,
        color: Color,
        scale: i32,
        span: Option<usize>,
        decoration: TextDecoration,
        line_height: i32,
        visible: bool,
        font_family: ContentString,
    ) {
        if self.pending_space && !self.pieces.is_empty() {
            let engine = text::engine_for(font_family.as_str());
            let space_width = (engine.space_width(scale) + self.text_style.word_spacing).max(1);
            self.pieces.push(Piece {
                text: " ".into(),
                color,
                scale,
                width: space_width,
                span: self.pending_span.or(span),
                decoration: self.pending_decoration.unwrap_or(decoration),
                vertical_align: VerticalAlign::Baseline,
                font_family,
                height: 0,
                line_height: self.pending_line_height,
                nodes: None,
                visible: self.pending_visible.unwrap_or(visible),
                boxes: None,
            });
            self.width += space_width;
        }
        self.pending_space = false;
        self.pending_span = None;
        self.pending_decoration = None;
        self.pending_line_height = 0;
        self.pending_visible = None;
        let engine = text::engine_for(font_family.as_str());
        let char_count = word.chars().count();
        if self.text_style.letter_spacing != 0 && char_count > 1 {
            for (index, ch) in word.chars().enumerate() {
                let text = ch.to_string();
                let mut width = engine.width(&text, scale);
                if index + 1 < char_count {
                    width = (width + self.text_style.letter_spacing).max(1);
                }
                self.pieces.push(Piece {
                    text,
                    color,
                    scale,
                    width,
                    span,
                    decoration,
                    vertical_align: VerticalAlign::Baseline,
                    font_family,
                    height: 0,
                    line_height,
                    nodes: None,
                    visible,
                    boxes: None,
                });
                self.width += width;
            }
            self.max_scale = self.max_scale.max(scale);
            return;
        }
        let width = engine.width(&word, scale);
        self.pieces.push(Piece {
            text: word,
            color,
            scale,
            width,
            span,
            decoration,
            vertical_align: VerticalAlign::Baseline,
            font_family,
            height: 0,
            line_height,
            nodes: None,
            visible,
            boxes: None,
        });
        self.width += width;
        self.max_scale = self.max_scale.max(scale);
    }

    fn finish(
        self,
        x: i32,
        y: i32,
        available: i32,
        ellipsis: bool,
        align: TextAlign,
        base: Direction,
        unicode_bidi: UnicodeBidi,
        spans: &[InlineSpan],
        recorder: &BoxRecorder,
        out: &mut Vec<Node>,
    ) -> i32 {
        let mut pieces = reorder_bidi(self.pieces, base, unicode_bidi);
        let mut width = self.width;
        if ellipsis && width > available {
            let (truncated, truncated_width) =
                truncate_line_with_ellipsis(pieces, available, self.max_scale);
            pieces = truncated;
            width = truncated_width;
        }
        let mut extra_per_space = 0;
        let mut extra_remainder = 0;
        let mut spaces_seen = 0;
        if align == TextAlign::Justify {
            let spaces = pieces
                .iter()
                .filter(|piece| piece.nodes.is_none() && piece.text == " ")
                .count();
            let extra = (available - width).max(0);
            if spaces > 0 && extra > 0 {
                extra_per_space = extra / spaces as i32;
                extra_remainder = extra % spaces as i32;
            }
        }
        let offset = match align {
            TextAlign::Left | TextAlign::Justify => 0,
            TextAlign::Center => (available - width) / 2,
            TextAlign::Right => available - width,
        }
        .max(0);
        let mut cursor = x + offset;
        let mut placed: Vec<(i32, Piece)> = Vec::new();
        for mut piece in pieces {
            let start = cursor;
            if align == TextAlign::Justify
                && piece.nodes.is_none()
                && piece.text == " "
                && (extra_per_space > 0 || spaces_seen < extra_remainder)
            {
                let mut add = extra_per_space;
                if spaces_seen < extra_remainder {
                    add += 1;
                }
                spaces_seen += 1;
                piece.width += add;
            }
            cursor += piece.width;
            placed.push((start, piece));
        }
        let line_height = placed.iter().fold(
            self.max_scale * (GLYPH_HEIGHT + 1),
            |height, (_, piece)| height.max(piece.height).max(piece.line_height),
        );
        // Each inline element paints one box around its run on this line;
        // a nested span's run also extends its ancestors' runs.
        let mut extents: Vec<(usize, i32, i32)> = Vec::new();
        for (start, piece) in &placed {
            let mut span = match piece.span {
                Some(span) if piece.nodes.is_none() => span,
                _ => continue,
            };
            loop {
                let end = *start + piece.width;
                match extents.iter_mut().find(|(id, _, _)| *id == span) {
                    Some((_, min_x, max_x)) => {
                        *min_x = (*min_x).min(*start);
                        *max_x = (*max_x).max(end);
                    }
                    None => extents.push((span, *start, end)),
                }
                match spans[span].parent {
                    Some(parent) => span = parent,
                    None => break,
                }
            }
        }
        extents.sort_by_key(|(span, _, _)| span_depth(spans, *span));
        for (span, min_x, max_x) in extents {
            let inline = &spans[span];
            let padding = inline.padding;
            let border = inline.border;
            let (offset_x, offset_y) = span_offset(spans, span);
            let box_x = min_x - padding.left - border.left + offset_x;
            let box_width =
                (max_x - min_x) + padding.left + padding.right + border.left + border.right;
            let box_y = y - padding.top - border.top + offset_y;
            let box_height =
                line_height + padding.top + padding.bottom + border.top + border.bottom;
            recorder.record_union(inline.key, Rect::new(box_x, box_y, box_width, box_height));
            if !inline.visible {
                continue;
            }
            if let Some(background) = inline.background {
                if box_width > 0 && box_height > 0 {
                    out.push(Node::fill(
                        Rect::new(box_x, box_y, box_width, box_height),
                        background,
                    ));
                }
            }
            let border_color = inline.border_color.unwrap_or(inline.color);
            paint_border(
                box_x,
                box_y,
                box_width,
                box_height,
                border,
                border_color,
                inline.border_style,
                out,
            );
        }
        for (start, mut piece) in placed {
            if piece.nodes.is_some() {
                let align_offset = match piece.vertical_align {
                    VerticalAlign::Bottom => (line_height - piece.height).max(0),
                    VerticalAlign::Middle => ((line_height - piece.height) / 2).max(0),
                    VerticalAlign::Top | VerticalAlign::Baseline => 0,
                    VerticalAlign::Length(px) => -px,
                    VerticalAlign::Percent(pct) => -((line_height * pct) / 100),
                };
                let (offset_x, offset_y) = piece
                    .span
                    .map(|span| span_offset(spans, span))
                    .unwrap_or((0, 0));
                if let Some(boxes) = piece.boxes.take() {
                    recorder.merge_shifted(boxes, start + offset_x, y + align_offset + offset_y);
                }
                if let Some(nodes) = piece.nodes.take() {
                    for mut node in nodes {
                        shift_node(
                            &mut node,
                            start + offset_x,
                            y + align_offset + offset_y,
                        );
                        out.push(node);
                    }
                }
                continue;
            }
            if piece.text.trim().is_empty() {
                continue;
            }
            if !piece.visible {
                continue;
            }
            let (offset_x, offset_y) = piece
                .span
                .map(|span| span_offset(spans, span))
                .unwrap_or((0, 0));
            let text_x = start + offset_x;
            let text_y = y + offset_y;
            let bounds = Rect::new(
                text_x,
                text_y,
                piece.width.max(1),
                piece.scale * GLYPH_HEIGHT,
            );
            if let Some(shadow) = self.text_style.text_shadow {
                out.push(text::text_node_for_family(
                    Rect::new(
                        text_x + shadow.dx,
                        text_y + shadow.dy,
                        piece.width.max(1),
                        piece.scale * GLYPH_HEIGHT,
                    ),
                    &piece.text,
                    shadow.color,
                    piece.scale,
                    piece.font_family.as_str(),
                ));
            }
            if self.text_style.bold {
                out.push(text::text_node_for_family(
                    Rect::new(
                        text_x + piece.scale.max(1),
                        text_y,
                        piece.width.max(1),
                        piece.scale * GLYPH_HEIGHT,
                    ),
                    &piece.text,
                    piece.color,
                    piece.scale,
                    piece.font_family.as_str(),
                ));
            }
            out.push(text::text_node_for_family(
                bounds,
                &piece.text,
                piece.color,
                piece.scale,
                piece.font_family.as_str(),
            ));
            let scale = piece.scale.max(1);
            let width = piece.width.max(1);
            let decoration_color = piece.decoration.color.unwrap_or(piece.color);
            let decoration_style = piece.decoration.style;
            if piece.decoration.underline {
                paint_decoration_line(
                    out,
                    text_x,
                    text_y + GLYPH_HEIGHT * scale,
                    width,
                    scale,
                    decoration_color,
                    decoration_style,
                );
            }
            if piece.decoration.line_through {
                paint_decoration_line(
                    out,
                    text_x,
                    text_y + (GLYPH_HEIGHT / 2) * scale,
                    width,
                    scale,
                    decoration_color,
                    decoration_style,
                );
            }
            if piece.decoration.overline {
                paint_decoration_line(
                    out,
                    text_x,
                    text_y,
                    width,
                    scale,
                    decoration_color,
                    decoration_style,
                );
            }
        }
        line_height
    }
}

fn paint_decoration_line(
    out: &mut Vec<Node>,
    x: i32,
    y: i32,
    width: i32,
    scale: i32,
    color: Color,
    style: TextDecorationStyle,
) {
    let thickness = scale.max(1);
    let width = width.max(1);
    match style {
        TextDecorationStyle::Solid => {
            out.push(Node::fill(Rect::new(x, y, width, thickness), color));
        }
        TextDecorationStyle::Double => {
            out.push(Node::fill(Rect::new(x, y, width, thickness), color));
            out.push(Node::fill(
                Rect::new(x, y + thickness + 1, width, thickness),
                color,
            ));
        }
        TextDecorationStyle::Dotted => {
            let step = thickness * 2 + 1;
            let mut offset = 0;
            while offset < width {
                let dot = thickness.min(width - offset);
                out.push(Node::fill(Rect::new(x + offset, y, dot, thickness), color));
                offset += step;
            }
        }
        TextDecorationStyle::Dashed => {
            let dash = thickness * 3;
            let gap = thickness * 2;
            let mut offset = 0;
            while offset < width {
                let length = dash.min(width - offset);
                out.push(Node::fill(Rect::new(x + offset, y, length, thickness), color));
                offset += dash + gap;
            }
        }
    }
}

const MAX_BACKGROUND_TILES: i32 = 256;

fn background_position_length(length: Length, basis: i32) -> i32 {
    match length {
        Length::Px(px) => px,
        Length::Percent(pct) => ((basis as i64 * pct as i64) / 100) as i32,
        _ => resolve_length(length, basis),
    }
}

fn background_size_length(length: Length, basis: i32) -> i32 {
    match length {
        Length::Px(px) => px.max(1),
        Length::Percent(pct) => ((basis as i64 * pct as i64) / 100).max(1) as i32,
        _ => resolve_length(length, basis).max(1),
    }
}

fn resolve_background_tile(
    style: &ComputedStyle,
    image_w: i32,
    image_h: i32,
    box_w: i32,
    box_h: i32,
) -> (i32, i32) {
    let image_w = image_w.max(1);
    let image_h = image_h.max(1);
    let box_w = box_w.max(1);
    let box_h = box_h.max(1);
    match style.background_size {
        BackgroundSize::Auto => (image_w, image_h),
        BackgroundSize::Cover => {
            let scale = (box_w as f64 / image_w as f64).max(box_h as f64 / image_h as f64);
            (
                (image_w as f64 * scale).round().max(1.0) as i32,
                (image_h as f64 * scale).round().max(1.0) as i32,
            )
        }
        BackgroundSize::Contain => {
            let scale = (box_w as f64 / image_w as f64).min(box_h as f64 / image_h as f64);
            (
                (image_w as f64 * scale).round().max(1.0) as i32,
                (image_h as f64 * scale).round().max(1.0) as i32,
            )
        }
        BackgroundSize::Explicit { width, height } => {
            let w = width.map(|length| background_size_length(length, box_w));
            let h = height.map(|length| background_size_length(length, box_h));
            match (w, h) {
                (Some(w), Some(h)) => (w, h),
                (Some(w), None) => (
                    w,
                    ((image_h as i64 * w as i64) / image_w as i64).max(1) as i32,
                ),
                (None, Some(h)) => (
                    ((image_w as i64 * h as i64) / image_h as i64).max(1) as i32,
                    h,
                ),
                (None, None) => (image_w, image_h),
            }
        }
    }
}

fn paint_background_image(
    out: &mut Vec<Node>,
    image: &jawn_ui::ImageData,
    box_rect: Rect,
    style: &ComputedStyle,
) {
    let (tile_w, tile_h) = resolve_background_tile(
        style,
        image.width as i32,
        image.height as i32,
        box_rect.width,
        box_rect.height,
    );
    let (pos_x_length, pos_y_length) = style.background_position;
    let pos_x = background_position_length(pos_x_length, box_rect.width - tile_w);
    let pos_y = background_position_length(pos_y_length, box_rect.height - tile_h);
    let mut xs: Vec<i32> = Vec::new();
    if style.background_repeat_x {
        let phase = pos_x.rem_euclid(tile_w.max(1));
        let mut x = box_rect.x + phase;
        if phase > 0 {
            x -= tile_w;
        }
        while x < box_rect.x + box_rect.width && xs.len() < MAX_BACKGROUND_TILES as usize {
            xs.push(x);
            x += tile_w.max(1);
        }
    } else {
        xs.push(box_rect.x + pos_x);
    }
    let mut ys: Vec<i32> = Vec::new();
    if style.background_repeat_y {
        let phase = pos_y.rem_euclid(tile_h.max(1));
        let mut y = box_rect.y + phase;
        if phase > 0 {
            y -= tile_h;
        }
        while y < box_rect.y + box_rect.height && ys.len() < MAX_BACKGROUND_TILES as usize {
            ys.push(y);
            y += tile_h.max(1);
        }
    } else {
        ys.push(box_rect.y + pos_y);
    }
    let mut count = 0i32;
    'tiles: for y in ys {
        for &x in &xs {
            if count >= MAX_BACKGROUND_TILES {
                break 'tiles;
            }
            out.push(
                Node::image(Rect::new(x, y, tile_w, tile_h), image.clone()).with_clip(box_rect),
            );
            count += 1;
        }
    }
}

fn span_offset(spans: &[InlineSpan], index: usize) -> (i32, i32) {
    let mut dx = 0;
    let mut dy = 0;
    let mut current = Some(index);
    while let Some(span) = current {
        dx += spans[span].offset_x;
        dy += spans[span].offset_y;
        current = spans[span].parent;
    }
    (dx, dy)
}

fn span_depth(spans: &[InlineSpan], index: usize) -> usize {
    let mut depth = 0;
    let mut parent = spans[index].parent;
    while let Some(current) = parent {
        depth += 1;
        parent = spans[current].parent;
    }
    depth
}

fn gradient_color(gradient: &LinearGradient, t: i32) -> Color {
    let t = t.clamp(0, 100);
    let mut previous: Option<GradientStop> = None;
    for stop in gradient.stops.iter().flatten() {
        if stop.offset >= t {
            if let Some(prev) = previous {
                if stop.offset == prev.offset {
                    return stop.color;
                }
                let span = (stop.offset - prev.offset).max(1);
                let f = ((t - prev.offset) * 255 / span).clamp(0, 255);
                let mix = |a: u8, b: u8| -> u8 {
                    ((a as i32 * (255 - f) + b as i32 * f) / 255) as u8
                };
                return Color::rgba(
                    mix(prev.color.r, stop.color.r),
                    mix(prev.color.g, stop.color.g),
                    mix(prev.color.b, stop.color.b),
                    mix(prev.color.a, stop.color.a),
                );
            }
            return stop.color;
        }
        previous = Some(*stop);
    }
    gradient
        .stops
        .iter()
        .flatten()
        .last()
        .map(|stop| stop.color)
        .unwrap_or(Color::TRANSPARENT)
}

fn paint_linear_gradient(out: &mut Vec<Node>, rect: Rect, gradient: &LinearGradient) {
    if rect.width <= 0 || rect.height <= 0 || gradient.count == 0 {
        return;
    }
    if gradient.horizontal {
        let step = (rect.width / 256).max(1);
        let mut x = 0;
        while x < rect.width {
            let width = step.min(rect.width - x);
            let t = if rect.width <= 1 {
                0
            } else {
                (x + width / 2) * 100 / rect.width
            };
            out.push(Node::fill(
                Rect::new(rect.x + x, rect.y, width, rect.height),
                gradient_color(gradient, t),
            ));
            x += width;
        }
    } else {
        let step = (rect.height / 256).max(1);
        let mut y = 0;
        while y < rect.height {
            let height = step.min(rect.height - y);
            let t = if rect.height <= 1 {
                0
            } else {
                (y + height / 2) * 100 / rect.height
            };
            out.push(Node::fill(
                Rect::new(rect.x, rect.y + y, rect.width, height),
                gradient_color(gradient, t),
            ));
            y += height;
        }
    }
}

fn paint_border_run(
    out: &mut Vec<Node>,
    x: i32,
    y: i32,
    length: i32,
    thickness: i32,
    color: Color,
    style: BorderStyle,
    horizontal: bool,
) {
    if length <= 0 || thickness <= 0 || style == BorderStyle::None {
        return;
    }
    let (on, off) = match style {
        BorderStyle::Solid => (length, 0),
        BorderStyle::Dashed => (2, 2),
        BorderStyle::Dotted => (1, 1),
        BorderStyle::None => return,
    };
    let mut along = 0;
    while along < length {
        let len = if off == 0 {
            length
        } else {
            on.min(length - along)
        };
        if len > 0 {
            let rect = if horizontal {
                Rect::new(x + along, y, len, thickness)
            } else {
                Rect::new(x, y + along, thickness, len)
            };
            out.push(Node::fill(rect, color));
        }
        if off == 0 {
            break;
        }
        along += on + off;
    }
}

fn paint_border(
    box_x: i32,
    box_y: i32,
    box_width: i32,
    box_height: i32,
    border: Edges,
    color: Color,
    style: BorderStyle,
    out: &mut Vec<Node>,
) {
    if style == BorderStyle::None {
        return;
    }
    paint_border_run(out, box_x, box_y, box_width, border.top, color, style, true);
    paint_border_run(
        out,
        box_x,
        box_y + box_height - border.bottom,
        box_width,
        border.bottom,
        color,
        style,
        true,
    );
    paint_border_run(out, box_x, box_y, box_height, border.left, color, style, false);
    paint_border_run(
        out,
        box_x + box_width - border.right,
        box_y,
        box_height,
        border.right,
        color,
        style,
        false,
    );
}

fn paint_border_sides(
    box_x: i32,
    box_y: i32,
    box_width: i32,
    box_height: i32,
    border: Edges,
    colors: [Color; 4],
    styles: [BorderStyle; 4],
    out: &mut Vec<Node>,
) {
    let edges = [
        (box_x, box_y, box_width, border.top, true),
        (
            box_x + box_width - border.right,
            box_y,
            box_height,
            border.right,
            false,
        ),
        (
            box_x,
            box_y + box_height - border.bottom,
            box_width,
            border.bottom,
            true,
        ),
        (box_x, box_y, box_height, border.left, false),
    ];
    for (index, (x, y, length, thickness, horizontal)) in edges.into_iter().enumerate() {
        paint_border_run(
            out,
            x,
            y,
            length,
            thickness,
            colors[index],
            styles[index],
            horizontal,
        );
    }
}

fn apply_text_transform(text: &str, transform: TextTransform) -> String {
    match transform {
        TextTransform::None => text.to_string(),
        TextTransform::Uppercase => text.to_uppercase(),
        TextTransform::Lowercase => text.to_lowercase(),
        TextTransform::Capitalize => {
            let mut out = String::with_capacity(text.len());
            let mut start = true;
            for ch in text.chars() {
                if start && ch.is_alphabetic() {
                    out.extend(ch.to_uppercase());
                } else {
                    out.push(ch);
                }
                start = ch.is_whitespace();
            }
            out
        }
    }
}

/// Text node content after `text-transform`, `hyphens` and `tab-size` styling.
fn styled_inline_text(text: &str, style: &ComputedStyle) -> String {
    let transformed = apply_text_transform(text, style.text_transform);
    let cleaned: String = if style.hyphens == Hyphens::None {
        transformed
            .chars()
            .filter(|ch| *ch != '\u{00ad}')
            .collect()
    } else {
        transformed
    };
    if cleaned.contains('\t') {
        let tab_px = match style.tab_size {
            TabSize::Spaces(count) => {
                count.max(1) * text::engine_for(style.font_family_css.as_str()).space_width(style.font_scale).max(1)
            }
            TabSize::Pixels(px) => px.max(1),
        };
        text::expand_tabs(&cleaned, style.font_scale, tab_px)
    } else {
        cleaned
    }
}

/// Paint rectangle for a replaced element (`object-fit` + `object-position`)
/// inside `box_rect` given the image's intrinsic size.
fn object_fit_rect(
    style: &ComputedStyle,
    box_rect: Rect,
    intrinsic_w: u32,
    intrinsic_h: u32,
) -> Rect {
    let box_w = box_rect.width.max(1);
    let box_h = box_rect.height.max(1);
    let image_w = intrinsic_w.max(1) as f64;
    let image_h = intrinsic_h.max(1) as f64;
    let (draw_w, draw_h) = match style.object_fit {
        ObjectFit::Fill => (box_w as f64, box_h as f64),
        ObjectFit::None => (image_w, image_h),
        ObjectFit::Contain | ObjectFit::ScaleDown => {
            let mut scale = (box_w as f64 / image_w).min(box_h as f64 / image_h);
            if style.object_fit == ObjectFit::ScaleDown {
                scale = scale.min(1.0);
            }
            (image_w * scale, image_h * scale)
        }
        ObjectFit::Cover => {
            let scale = (box_w as f64 / image_w).max(box_h as f64 / image_h);
            (image_w * scale, image_h * scale)
        }
    };
    let draw_w = (draw_w.round() as i32).max(1);
    let draw_h = (draw_h.round() as i32).max(1);
    let position_offset = |length: Length, spare: i32| -> i32 {
        if spare == 0 {
            return 0;
        }
        match length {
            // When the drawn picture is smaller than the box, spare is
            // positive and a percentage moves it in from the left/top. When
            // object-fit: cover makes it larger, spare is negative and the
            // percentage is the crop offset (50% is half the overhang, so a
            // centred crop takes the middle of the picture, not its top-left).
            Length::Percent(percent) => ((spare as i64 * percent as i64) / 100) as i32,
            Length::Px(px) => px.clamp(spare.min(0), spare.max(0)),
            _ => 0,
        }
    };
    let (position_x, position_y) = style.object_position;
    let x = box_rect.x + position_offset(position_x, box_w - draw_w);
    let y = box_rect.y + position_offset(position_y, box_h - draw_h);
    Rect::new(x, y, draw_w, draw_h)
}

fn relative_offset(style: &ComputedStyle, basis: i32) -> (i32, i32) {
    let dx = match (style.left, style.right) {
        (Some(left), _) => resolve_length(left, basis),
        (None, Some(right)) => -resolve_length(right, basis),
        _ => 0,
    };
    let dy = match (style.top, style.bottom) {
        (Some(top), _) => resolve_length(top, basis),
        (None, Some(bottom)) => -resolve_length(bottom, basis),
        _ => 0,
    };
    (dx, dy)
}

/// Shorten a line that overflows `available` to fit an ellipsis.
fn truncate_line_with_ellipsis(
    pieces: Vec<Piece>,
    available: i32,
    max_scale: i32,
) -> (Vec<Piece>, i32) {
    let (color, scale, span, decoration, line_height, font_family) = {
        let source = pieces
            .iter()
            .rev()
            .find(|piece| piece.nodes.is_none() && piece.visible && !piece.text.is_empty())
            .or_else(|| pieces.iter().rev().find(|piece| piece.nodes.is_none()));
        match source {
            Some(piece) => (
                piece.color,
                piece.scale.max(1),
                piece.span,
                piece.decoration,
                piece.line_height,
                piece.font_family,
            ),
            None => (
                Color::BLACK,
                max_scale.max(1),
                None,
                TextDecoration::default(),
                0,
                ContentString::EMPTY,
            ),
        }
    };
    let ellipsis = "\u{2026}";
    let ellipsis_width = text::engine_for(font_family.as_str()).width(ellipsis, scale);
    let budget = (available - ellipsis_width).max(0);
    let mut kept: Vec<Piece> = Vec::new();
    let mut used = 0i32;
    for mut piece in pieces {
        if used + piece.width <= budget {
            used += piece.width;
            kept.push(piece);
            continue;
        }
        if piece.nodes.is_none() && !piece.text.is_empty() {
            let remaining = (budget - used).max(0);
            let fitted = fit_text_prefix(&piece.text, piece.scale, remaining, piece.font_family.as_str());
            if !fitted.is_empty() {
                let width = text::engine_for(piece.font_family.as_str()).width(&fitted, piece.scale);
                piece.text = fitted;
                piece.width = width;
                used += width;
                kept.push(piece);
            }
        }
        break;
    }
    while matches!(kept.last(), Some(piece) if piece.nodes.is_none() && piece.text.trim().is_empty()) {
        if let Some(dropped) = kept.pop() {
            used -= dropped.width;
        }
    }
    kept.push(Piece {
        text: ellipsis.to_string(),
        color,
        scale,
        width: ellipsis_width,
        span,
        decoration,
        vertical_align: VerticalAlign::Baseline,
        font_family,
        height: 0,
        line_height,
        nodes: None,
        visible: true,
        boxes: None,
    });
    (kept, used + ellipsis_width)
}

fn fit_text_prefix(text: &str, scale: i32, max_width: i32, family: &str) -> String {
    if max_width <= 0 {
        return String::new();
    }
    let engine = text::engine_for(family);
    if engine.width(text, scale) <= max_width {
        return text.to_string();
    }
    let mut prefix = String::new();
    for ch in text.chars() {
        prefix.push(ch);
        if engine.width(&prefix, scale) > max_width {
            prefix.pop();
            break;
        }
    }
    prefix
}

fn layout_inline(
    items: &[InlineItem],
    x: i32,
    y: i32,
    width: i32,
    align: TextAlign,
    direction: Direction,
    unicode_bidi: UnicodeBidi,
    text_style: LineTextStyle,
    spans: &[InlineSpan],
    floats: Option<&FloatContext>,
    indent: i32,
    recorder: &BoxRecorder,
    out: &mut Vec<Node>,
) -> i32 {
    layout_inline_flow(
        items, x, y, width, align, direction, unicode_bidi, text_style, spans, floats, indent, false,
        recorder, out,
    )
}

fn layout_inline_flow(
    items: &[InlineItem],
    x: i32,
    y: i32,
    width: i32,
    align: TextAlign,
    direction: Direction,
    unicode_bidi: UnicodeBidi,
    text_style: LineTextStyle,
    spans: &[InlineSpan],
    floats: Option<&FloatContext>,
    indent: i32,
    ellipsis: bool,
    recorder: &BoxRecorder,
    out: &mut Vec<Node>,
) -> i32 {
    let mut cursor = 0i32;
    let mut current = LineState::new();
    current.text_style = text_style;
    let mut finished: Vec<LineState> = Vec::new();
    let mut emitted = 0usize;
    let mut line_x = x;
    let mut line_width = width;
    if let Some(ctx) = floats {
        let (left, avail, new_y) = ctx.free_region(x, width, y, GLYPH_HEIGHT + 1);
        if new_y > y {
            cursor = new_y - y;
        }
        line_x = x + left;
        line_width = avail;
    }
    if indent > 0 {
        line_x += indent;
        line_width = (line_width - indent).max(1);
    }
    let flow = LineFlow {
        x,
        y,
        width,
        align,
        direction,
        unicode_bidi,
        text_style,
        floats,
        spans,
        recorder,
        ellipsis,
    };
    for item in items {
        match item {
            InlineItem::Break(key) => {
                let line_height = current
                    .pieces
                    .iter()
                    .fold(current.max_scale * (GLYPH_HEIGHT + 1), |height, piece| {
                        height.max(piece.height).max(piece.line_height)
                    })
                    .max(1);
                let br_x = line_x + current.width;
                recorder.record_union(*key, Rect::new(br_x, flow.y + cursor, 0, line_height));
                finished.push(current.take_line());
            }
            InlineItem::Spacer(span) => {
                if let Some(inline) = spans.get(*span) {
                    let pen_x = line_x + current.width;
                    recorder.record_union(
                        inline.key,
                        Rect::new(pen_x, flow.y + cursor, 0, inline.line_height.max(1)),
                    );
                }
            }
            InlineItem::Text(
                text,
                color,
                scale,
                span,
                decoration,
                white_space,
                line_height,
                word_break,
                visible,
                font_family,
            ) => {
                let white_space = *white_space;
                let wrap_width = if matches!(white_space, WhiteSpace::Nowrap | WhiteSpace::Pre) {
                    i32::MAX / 4
                } else {
                    line_width
                };
                let preserve = matches!(white_space, WhiteSpace::Pre | WhiteSpace::PreWrap);
                let keep_newlines = matches!(
                    white_space,
                    WhiteSpace::Pre | WhiteSpace::PreWrap | WhiteSpace::PreLine
                );
                let segments: Vec<&str> = if keep_newlines {
                    text.split('\n').collect()
                } else {
                    vec![text.as_str()]
                };
                for (index, segment) in segments.iter().enumerate() {
                    if preserve {
                        for chunk in preserved_chunks(segment) {
                            emit_preserved(
                                chunk,
                                *color,
                                *scale,
                                *span,
                                *decoration,
                                *line_height,
                                *visible,
                                wrap_width,
                                *font_family,
                                &mut current,
                                &mut finished,
                            );
                            drain_finished(
                                &mut finished,
                                &flow,
                                &mut cursor,
                                &mut emitted,
                                &mut line_x,
                                &mut line_width,
                                out,
                            );
                        }
                    } else {
                        for piece in text::engine_for(font_family.as_str()).pieces(segment) {
                            match piece {
                                TextPiece::Space => {
                                    current.pending_space = true;
                                    current.pending_span = *span;
                                    current.pending_decoration = Some(*decoration);
                                    current.pending_line_height = *line_height;
                                    current.pending_visible = Some(*visible);
                                }
                                TextPiece::Word(word) => emit_word(
                                    &word,
                                    *color,
                                    *scale,
                                    *span,
                                    *decoration,
                                    *line_height,
                                    *word_break,
                                    *visible,
                                    wrap_width,
                                    *font_family,
                                    &mut current,
                                    &mut finished,
                                ),
                            }
                            drain_finished(
                                &mut finished,
                                &flow,
                                &mut cursor,
                                &mut emitted,
                                &mut line_x,
                                &mut line_width,
                                out,
                            );
                        }
                    }
                    if index + 1 < segments.len() {
                        finished.push(current.take_line());
                        drain_finished(
                            &mut finished,
                            &flow,
                            &mut cursor,
                            &mut emitted,
                            &mut line_x,
                            &mut line_width,
                            out,
                        );
                    }
                }
            }
            InlineItem::Atomic(atomic) => {
                emit_atomic(
                    InlineAtomic {
                        width: atomic.width,
                        height: atomic.height,
                        vertical_align: atomic.vertical_align,
                        nodes: atomic.nodes.clone(),
                        boxes: atomic.boxes.clone(),
                        span: atomic.span,
                    },
                    line_width,
                    &mut current,
                    &mut finished,
                );
                drain_finished(
                    &mut finished,
                    &flow,
                    &mut cursor,
                    &mut emitted,
                    &mut line_x,
                    &mut line_width,
                    out,
                );
            }
        }
    }
    if !current.pieces.is_empty() || emitted == 0 {
        let final_align = if align == TextAlign::Justify {
            TextAlign::Left
        } else {
            align
        };
        cursor += current.finish(
            line_x,
            y + cursor,
            line_width,
            ellipsis,
            final_align,
            direction,
            unicode_bidi,
            spans,
            recorder,
            out,
        );
    }
    cursor
}

/// Where the lines of one inline formatting context start and how wide they are.
struct LineFlow<'a> {
    x: i32,
    y: i32,
    width: i32,
    align: TextAlign,
    direction: Direction,
    unicode_bidi: UnicodeBidi,
    text_style: LineTextStyle,
    floats: Option<&'a FloatContext>,
    spans: &'a [InlineSpan],
    recorder: &'a BoxRecorder,
    ellipsis: bool,
}

/// Finish queued lines, advancing the cursor and re-basing the line box on
/// any floats it slips past.
fn drain_finished(
    finished: &mut Vec<LineState>,
    flow: &LineFlow,
    cursor: &mut i32,
    emitted: &mut usize,
    line_x: &mut i32,
    line_width: &mut i32,
    out: &mut Vec<Node>,
) {
    while !finished.is_empty() {
        let line = finished.remove(0);
        *cursor += line.finish(
            *line_x,
            flow.y + *cursor,
            *line_width,
            flow.ellipsis,
            flow.align,
            flow.direction,
            flow.unicode_bidi,
            flow.spans,
            flow.recorder,
            out,
        );
        *emitted += 1;
        *line_x = flow.x;
        *line_width = flow.width;
        if let Some(ctx) = flow.floats {
            let (left, avail, new_y) = ctx.free_region(
                flow.x,
                flow.width,
                flow.y + *cursor,
                GLYPH_HEIGHT + 1,
            );
            if new_y > flow.y + *cursor {
                *cursor = new_y - flow.y;
            }
            *line_x = flow.x + left;
            *line_width = avail;
        }
    }
}

/// Split a preserved-whitespace run into wrap chunks: each word together with
/// the spaces that follow it, so a break never drops a preserved space.
fn preserved_chunks(text: &str) -> Vec<String> {
    let mut chunks: Vec<String> = Vec::new();
    let mut current = String::new();
    let mut has_word = false;
    for ch in text.chars() {
        if ch == ' ' || ch == '\t' {
            current.push(' ');
        } else {
            if has_word && current.ends_with(' ') {
                chunks.push(std::mem::take(&mut current));
                has_word = false;
            }
            current.push(ch);
            has_word = true;
        }
    }
    if !current.is_empty() {
        chunks.push(current);
    }
    chunks
}

/// Place one preserved-whitespace chunk, wrapping only when the mode allows.
fn emit_preserved(
    text: String,
    color: Color,
    scale: i32,
    span: Option<usize>,
    decoration: TextDecoration,
    line_height: i32,
    visible: bool,
    width: i32,
    font_family: ContentString,
    current: &mut LineState,
    lines: &mut Vec<LineState>,
) {
    let chunk_width = text::engine_for(font_family.as_str()).width(&text, scale);
    if !current.pieces.is_empty() && current.width + chunk_width > width {
        lines.push(current.take_line());
    }
    current.pending_space = false;
    current.pending_span = None;
    current.pending_decoration = None;
    current.pending_line_height = 0;
    current.pending_visible = None;
    current.pieces.push(Piece {
        text,
        color,
        scale,
        width: chunk_width,
        span,
        decoration,
        vertical_align: VerticalAlign::Baseline,
        font_family,
        height: 0,
        line_height,
        nodes: None,
        visible,
        boxes: None,
    });
    current.width += chunk_width;
    current.max_scale = current.max_scale.max(scale);
}

fn emit_atomic(
    atomic: InlineAtomic,
    width: i32,
    current: &mut LineState,
    lines: &mut Vec<LineState>,
) {
    let space_width = if current.pending_space && !current.pieces.is_empty() {
        text::engine().space_width(1)
    } else {
        0
    };
    if !current.pieces.is_empty() && current.width + space_width + atomic.width > width {
        lines.push(current.take_line());
    }
    if current.pending_space && !current.pieces.is_empty() {
        let space_width = text::engine().space_width(1);
        current.pieces.push(Piece {
            text: " ".into(),
            color: Color::BLACK,
            scale: 1,
            width: space_width,
            span: current.pending_span,
            decoration: current.pending_decoration.unwrap_or_default(),
            vertical_align: VerticalAlign::Baseline,
            font_family: ContentString::EMPTY,
            height: 0,
            line_height: current.pending_line_height,
            nodes: None,
            visible: current.pending_visible.unwrap_or(true),
            boxes: None,
        });
        current.width += space_width;
    }
    current.pending_space = false;
    current.pending_span = None;
    current.pending_decoration = None;
    current.pending_line_height = 0;
    current.pending_visible = None;
    current.width += atomic.width;
    current.pieces.push(Piece {
        text: String::new(),
        color: Color::BLACK,
        scale: 1,
        width: atomic.width,
        span: atomic.span,
        decoration: TextDecoration::default(),
        vertical_align: atomic.vertical_align,
        font_family: ContentString::EMPTY,
        height: atomic.height,
        line_height: 0,
        nodes: Some(atomic.nodes),
        visible: true,
        boxes: Some(atomic.boxes),
    });
}

fn emit_word(
    word: &str,
    color: Color,
    scale: i32,
    span: Option<usize>,
    decoration: TextDecoration,
    line_height: i32,
    word_break: WordBreak,
    visible: bool,
    width: i32,
    font_family: ContentString,
    current: &mut LineState,
    lines: &mut Vec<LineState>,
) {
    let engine = text::engine_for(font_family.as_str());
    let word_width = engine.width(word, scale);
    let space_width = if current.pending_space && !current.pieces.is_empty() {
        engine.space_width(scale)
    } else {
        0
    };
    match word_break {
        WordBreak::BreakAll if current.width + space_width + word_width > width => {
            emit_broken_word(
                word,
                color,
                scale,
                span,
                decoration,
                line_height,
                visible,
                width,
                font_family,
                current,
                lines,
            );
            return;
        }
        WordBreak::BreakWord if word_width > width => {
            if !current.pieces.is_empty() {
                lines.push(current.take_line());
            }
            emit_broken_word(
                word,
                color,
                scale,
                span,
                decoration,
                line_height,
                visible,
                width,
                font_family,
                current,
                lines,
            );
            return;
        }
        _ => {}
    }
    if !current.pieces.is_empty() && current.width + space_width + word_width > width {
        lines.push(current.take_line());
    }
    if current.pieces.is_empty() && word_width > width {
        if let Some((head, tail)) = engine.split_to_fit(word, scale, width) {
            current.push_word(head, color, scale, span, decoration, line_height, visible, font_family);
            lines.push(current.take_line());
            emit_word(
                &tail,
                color,
                scale,
                span,
                decoration,
                line_height,
                word_break,
                visible,
                width,
                font_family,
                current,
                lines,
            );
            return;
        }
    }
    current.push_word(word.to_string(), color, scale, span, decoration, line_height, visible, font_family);
}

/// Break a word between characters to fill the current line: `word-break:
/// break-all` uses it whenever a word overflows, `overflow-wrap: break-word`
/// only for a word wider than the line.
fn emit_broken_word(
    word: &str,
    color: Color,
    scale: i32,
    span: Option<usize>,
    decoration: TextDecoration,
    line_height: i32,
    visible: bool,
    width: i32,
    font_family: ContentString,
    current: &mut LineState,
    lines: &mut Vec<LineState>,
) {
    let engine = text::engine_for(font_family.as_str());
    let mut rest: String = word.to_string();
    while !rest.is_empty() {
        let space_width = if current.pending_space && !current.pieces.is_empty() {
            engine.space_width(scale)
        } else {
            0
        };
        let available = if current.pieces.is_empty() {
            width.max(1)
        } else {
            (width - current.width - space_width).max(0)
        };
        if engine.width(&rest, scale) <= available {
            current.push_word(rest, color, scale, span, decoration, line_height, visible, font_family);
            return;
        }
        if !current.pieces.is_empty() {
            let first: String = rest.chars().take(1).collect();
            if engine.width(&first, scale) > available {
                lines.push(current.take_line());
                continue;
            }
        }
        let mut head = String::new();
        let mut consumed = 0usize;
        for ch in rest.chars() {
            let mut probe = head.clone();
            probe.push(ch);
            if engine.width(&probe, scale) > available && consumed > 0 {
                break;
            }
            head = probe;
            consumed += 1;
        }
        if consumed == 0 {
            consumed = 1;
            head = rest.chars().take(1).collect();
        }
        rest = rest.chars().skip(consumed).collect();
        current.push_word(head, color, scale, span, decoration, line_height, visible, font_family);
        if !rest.is_empty() {
            lines.push(current.take_line());
        }
    }
}

/// SVG child geometry for element boxes (job 00001449).
///
/// jawn-web lays out an `<svg>` as a replaced box but computes no box for its
/// child elements (`g`, `path`, `circle`, ...), so their getBoundingClientRect
/// stayed empty and could not be compared with Qt WebEngine. This walks the
/// SVG subtree in user units — `viewBox` + `preserveAspectRatio` for the
/// viewport mapping, `transform` lists on groups and shapes, shape attribute
/// geometry and `use` references — and records a transformed bounding box for
/// every rendered child.
mod svg_layout {
    use super::{BoxRecorder, Element, HtmlNode, Rect};

    #[derive(Clone, Copy, Debug)]
    struct Mat {
        a: f64,
        b: f64,
        c: f64,
        d: f64,
        e: f64,
        f: f64,
    }

    impl Mat {
        fn identity() -> Mat {
            Mat { a: 1.0, b: 0.0, c: 0.0, d: 1.0, e: 0.0, f: 0.0 }
        }
        fn translate(tx: f64, ty: f64) -> Mat {
            Mat { a: 1.0, b: 0.0, c: 0.0, d: 1.0, e: tx, f: ty }
        }
        fn scale(sx: f64, sy: f64) -> Mat {
            Mat { a: sx, b: 0.0, c: 0.0, d: sy, e: 0.0, f: 0.0 }
        }
        fn mul(self, other: Mat) -> Mat {
            Mat {
                a: self.a * other.a + self.c * other.b,
                b: self.b * other.a + self.d * other.b,
                c: self.a * other.c + self.c * other.d,
                d: self.b * other.c + self.d * other.d,
                e: self.a * other.e + self.c * other.f + self.e,
                f: self.b * other.e + self.d * other.f + self.f,
            }
        }
        fn point(self, x: f64, y: f64) -> (f64, f64) {
            (
                self.a * x + self.c * y + self.e,
                self.b * x + self.d * y + self.f,
            )
        }
    }

    #[derive(Clone, Copy, Debug)]
    struct BBox {
        min_x: f64,
        min_y: f64,
        max_x: f64,
        max_y: f64,
    }

    impl BBox {
        fn new(x: f64, y: f64) -> BBox {
            BBox { min_x: x, min_y: y, max_x: x, max_y: y }
        }
        fn add(&mut self, x: f64, y: f64) {
            if !x.is_finite() || !y.is_finite() {
                return;
            }
            self.min_x = self.min_x.min(x);
            self.min_y = self.min_y.min(y);
            self.max_x = self.max_x.max(x);
            self.max_y = self.max_y.max(y);
        }
        fn union(self, other: BBox) -> BBox {
            BBox {
                min_x: self.min_x.min(other.min_x),
                min_y: self.min_y.min(other.min_y),
                max_x: self.max_x.max(other.max_x),
                max_y: self.max_y.max(other.max_y),
            }
        }
        fn map(self, m: Mat) -> BBox {
            let corners = [
                (self.min_x, self.min_y),
                (self.max_x, self.min_y),
                (self.max_x, self.max_y),
                (self.min_x, self.max_y),
            ];
            let (x0, y0) = m.point(corners[0].0, corners[0].1);
            let mut out = BBox::new(x0, y0);
            for (x, y) in corners.iter().skip(1) {
                let (px, py) = m.point(*x, *y);
                out.add(px, py);
            }
            out
        }
    }

    struct Scanner<'a> {
        bytes: &'a [u8],
        pos: usize,
    }

    impl<'a> Scanner<'a> {
        fn new(text: &'a str) -> Scanner<'a> {
            Scanner { bytes: text.as_bytes(), pos: 0 }
        }
        fn skip_sep(&mut self) {
            while self.pos < self.bytes.len()
                && matches!(self.bytes[self.pos], b' ' | b',' | b'\t' | b'\n' | b'\r')
            {
                self.pos += 1;
            }
        }
        fn peek_command(&mut self) -> Option<char> {
            self.skip_sep();
            if self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_alphabetic() {
                Some(self.bytes[self.pos] as char)
            } else {
                None
            }
        }
        fn command(&mut self) -> Option<char> {
            let c = self.peek_command()?;
            self.pos += 1;
            Some(c)
        }
        fn number(&mut self) -> Option<f64> {
            self.skip_sep();
            let start = self.pos;
            let len = self.bytes.len();
            if self.pos < len && (self.bytes[self.pos] == b'+' || self.bytes[self.pos] == b'-') {
                self.pos += 1;
            }
            let mut digits = false;
            while self.pos < len
                && (self.bytes[self.pos].is_ascii_digit() || self.bytes[self.pos] == b'.')
            {
                digits = true;
                self.pos += 1;
            }
            if digits && self.pos < len && (self.bytes[self.pos] == b'e' || self.bytes[self.pos] == b'E') {
                let save = self.pos;
                self.pos += 1;
                if self.pos < len && (self.bytes[self.pos] == b'+' || self.bytes[self.pos] == b'-') {
                    self.pos += 1;
                }
                let mut exp = false;
                while self.pos < len && self.bytes[self.pos].is_ascii_digit() {
                    exp = true;
                    self.pos += 1;
                }
                if !exp {
                    self.pos = save;
                }
            }
            if !digits {
                self.pos = start;
                return None;
            }
            std::str::from_utf8(&self.bytes[start..self.pos])
                .ok()
                .and_then(|text| text.parse::<f64>().ok())
        }
        fn flag(&mut self) -> Option<bool> {
            self.skip_sep();
            if self.pos < self.bytes.len()
                && (self.bytes[self.pos] == b'0' || self.bytes[self.pos] == b'1')
            {
                let value = self.bytes[self.pos] == b'1';
                self.pos += 1;
                Some(value)
            } else {
                None
            }
        }
        fn list(&mut self) -> Vec<f64> {
            let mut out = Vec::new();
            while let Some(n) = self.number() {
                out.push(n);
            }
            out
        }
    }

    fn number_list(text: &str) -> Vec<f64> {
        Scanner::new(text).list()
    }

    fn parse_transform(text: &str) -> Mat {
        let mut acc = Mat::identity();
        let bytes = text.as_bytes();
        let mut i = 0usize;
        while i < bytes.len() {
            while i < bytes.len() && (bytes[i] as char).is_whitespace() {
                i += 1;
            }
            let start = i;
            while i < bytes.len() && (bytes[i].is_ascii_alphabetic() || bytes[i] == b'-') {
                i += 1;
            }
            let name = &text[start..i];
            while i < bytes.len() && bytes[i] != b'(' {
                i += 1;
            }
            if i >= bytes.len() {
                break;
            }
            let open = i + 1;
            let mut close = open;
            while close < bytes.len() && bytes[close] != b')' {
                close += 1;
            }
            let args: Vec<f64> = number_list(&text[open..close.min(bytes.len())]);
            i = (close + 1).min(bytes.len());
            let t = match name {
                "matrix" if args.len() >= 6 => Mat {
                    a: args[0], b: args[1], c: args[2], d: args[3], e: args[4], f: args[5],
                },
                "translate" if !args.is_empty() => {
                    Mat::translate(args[0], *args.get(1).unwrap_or(&0.0))
                }
                "scale" if !args.is_empty() => {
                    let sx = args[0];
                    Mat::scale(sx, *args.get(1).unwrap_or(&sx))
                }
                "rotate" if !args.is_empty() => {
                    let angle = args[0].to_radians();
                    let (sin, cos) = angle.sin_cos();
                    let rot = Mat { a: cos, b: sin, c: -sin, d: cos, e: 0.0, f: 0.0 };
                    if args.len() >= 3 {
                        let (cx, cy) = (args[1], args[2]);
                        Mat::translate(cx, cy)
                            .mul(rot)
                            .mul(Mat::translate(-cx, -cy))
                    } else {
                        rot
                    }
                }
                "skewX" if !args.is_empty() => {
                    Mat { a: 1.0, b: 0.0, c: args[0].to_radians().tan(), d: 1.0, e: 0.0, f: 0.0 }
                }
                "skewY" if !args.is_empty() => {
                    Mat { a: 1.0, b: args[0].to_radians().tan(), c: 0.0, d: 1.0, e: 0.0, f: 0.0 }
                }
                _ => Mat::identity(),
            };
            acc = acc.mul(t);
        }
        acc
    }

    fn attr_num(el: &Element, name: &str, default: f64) -> f64 {
        el.attr(name)
            .and_then(|v| Scanner::new(v).number())
            .unwrap_or(default)
    }

    fn cubic_axis(p0: f64, p1: f64, p2: f64, p3: f64, add: &mut dyn FnMut(f64)) {
        add(p0);
        add(p3);
        let a = 3.0 * (-p0 + 3.0 * p1 - 3.0 * p2 + p3);
        let b = 6.0 * (p0 - 2.0 * p1 + p2);
        let c = 3.0 * (p1 - p0);
        let mut roots = Vec::new();
        if a.abs() < 1e-12 {
            if b.abs() > 1e-12 {
                roots.push(-c / b);
            }
        } else {
            let disc = b * b - 4.0 * a * c;
            if disc >= 0.0 {
                let r = disc.sqrt();
                roots.push((-b + r) / (2.0 * a));
                roots.push((-b - r) / (2.0 * a));
            }
        }
        for t in roots {
            if t > 0.0 && t < 1.0 {
                let mt = 1.0 - t;
                let value = mt * mt * mt * p0
                    + 3.0 * mt * mt * t * p1
                    + 3.0 * mt * t * t * p2
                    + t * t * t * p3;
                add(value);
            }
        }
    }

    fn quad_axis(p0: f64, p1: f64, p2: f64, add: &mut dyn FnMut(f64)) {
        add(p0);
        add(p2);
        let denom = p0 - 2.0 * p1 + p2;
        if denom.abs() > 1e-12 {
            let t = (p0 - p1) / denom;
            if t > 0.0 && t < 1.0 {
                let mt = 1.0 - t;
                add(mt * mt * p0 + 2.0 * mt * t * p1 + t * t * p2);
            }
        }
    }

    fn arc_points(
        p0: (f64, f64),
        mut rx: f64,
        mut ry: f64,
        x_rot: f64,
        large: bool,
        sweep: bool,
        p1: (f64, f64),
    ) -> Vec<(f64, f64)> {
        let mut points = vec![p0, p1];
        rx = rx.abs();
        ry = ry.abs();
        if rx <= 0.0 || ry <= 0.0 || (p0.0 - p1.0).abs() < 1e-12 && (p0.1 - p1.1).abs() < 1e-12 {
            return points;
        }
        let phi = x_rot.to_radians();
        let (sin_phi, cos_phi) = phi.sin_cos();
        let dx = (p0.0 - p1.0) / 2.0;
        let dy = (p0.1 - p1.1) / 2.0;
        let x1 = cos_phi * dx + sin_phi * dy;
        let y1 = -sin_phi * dx + cos_phi * dy;
        let lambda = (x1 * x1) / (rx * rx) + (y1 * y1) / (ry * ry);
        if lambda > 1.0 {
            let s = lambda.sqrt();
            rx *= s;
            ry *= s;
        }
        let num = rx * rx * ry * ry - rx * rx * y1 * y1 - ry * ry * x1 * x1;
        let den = rx * rx * y1 * y1 + ry * ry * x1 * x1;
        let coef = if den > 0.0 { (num.max(0.0) / den).sqrt() } else { 0.0 }
            * if large != sweep { 1.0 } else { -1.0 };
        let cxp = coef * rx * y1 / ry;
        let cyp = -coef * ry * x1 / rx;
        let cx = cos_phi * cxp - sin_phi * cyp + (p0.0 + p1.0) / 2.0;
        let cy = sin_phi * cxp + cos_phi * cyp + (p0.1 + p1.1) / 2.0;
        let angle = |ux: f64, uy: f64, vx: f64, vy: f64| -> f64 {
            let dot = ux * vx + uy * vy;
            let len = (ux * ux + uy * uy).sqrt() * (vx * vx + vy * vy).sqrt();
            let mut a = if len > 0.0 { (dot / len).clamp(-1.0, 1.0).acos() } else { 0.0 };
            if ux * vy - uy * vx < 0.0 {
                a = -a;
            }
            a
        };
        let theta = angle(1.0, 0.0, (x1 - cxp) / rx, (y1 - cyp) / ry);
        let mut delta = angle(
            (x1 - cxp) / rx,
            (y1 - cyp) / ry,
            (-x1 - cxp) / rx,
            (-y1 - cyp) / ry,
        );
        if !sweep && delta > 0.0 {
            delta -= std::f64::consts::TAU;
        } else if sweep && delta < 0.0 {
            delta += std::f64::consts::TAU;
        }
        let steps = 24;
        for step in 1..steps {
            let t = theta + delta * (step as f64 / steps as f64);
            let (sin_t, cos_t) = t.sin_cos();
            let x = cx + cos_phi * rx * cos_t - sin_phi * ry * sin_t;
            let y = cy + sin_phi * rx * cos_t + cos_phi * ry * sin_t;
            points.push((x, y));
        }
        points
    }

    fn path_bbox(d: &str) -> Option<BBox> {
        let mut scan = Scanner::new(d);
        let mut bbox: Option<BBox> = None;
        fn add(b: &mut Option<BBox>, x: f64, y: f64) {
            if !x.is_finite() || !y.is_finite() {
                return;
            }
            match b {
                Some(existing) => existing.add(x, y),
                None => *b = Some(BBox::new(x, y)),
            }
        }
        let mut cur = (0.0f64, 0.0f64);
        let mut sub = (0.0f64, 0.0f64);
        let mut ctrl: Option<(f64, f64)> = None;
        let mut last = '\0';
        while let Some(first) = scan.command() {
            let mut cmd = first;
            loop {
                if cmd == 'Z' || cmd == 'z' {
                    cur = sub;
                    ctrl = None;
                    last = 'Z';
                    break;
                }
                scan.skip_sep();
                if scan.peek_command().is_some() {
                    break;
                }
                let rel = cmd.is_ascii_lowercase();
                let base = if rel { cur } else { (0.0, 0.0) };
                let upper = cmd.to_ascii_uppercase();
                match upper {
                    'M' => {
                        let (Some(x), Some(y)) = (scan.number(), scan.number()) else { break };
                        cur = (base.0 + x, base.1 + y);
                        sub = cur;
                        add(&mut bbox, cur.0, cur.1);
                        ctrl = None;
                        last = 'M';
                        cmd = if rel { 'l' } else { 'L' };
                    }
                    'L' => {
                        let (Some(x), Some(y)) = (scan.number(), scan.number()) else { break };
                        cur = (base.0 + x, base.1 + y);
                        add(&mut bbox, cur.0, cur.1);
                        ctrl = None;
                        last = 'L';
                    }
                    'H' => {
                        let Some(x) = scan.number() else { break };
                        cur.0 = if rel { cur.0 + x } else { x };
                        add(&mut bbox, cur.0, cur.1);
                        ctrl = None;
                        last = 'H';
                    }
                    'V' => {
                        let Some(y) = scan.number() else { break };
                        cur.1 = if rel { cur.1 + y } else { y };
                        add(&mut bbox, cur.0, cur.1);
                        ctrl = None;
                        last = 'V';
                    }
                    'C' | 'S' => {
                        let (c1, c2, p) = if upper == 'C' {
                            let (Some(x1), Some(y1), Some(x2), Some(y2), Some(x), Some(y)) =
                                (scan.number(), scan.number(), scan.number(), scan.number(), scan.number(), scan.number())
                            else { break };
                            ((base.0 + x1, base.1 + y1), (base.0 + x2, base.1 + y2), (base.0 + x, base.1 + y))
                        } else {
                            let (Some(x2), Some(y2), Some(x), Some(y)) =
                                (scan.number(), scan.number(), scan.number(), scan.number())
                            else { break };
                            let c1 = if matches!(last, 'C' | 'S') {
                                match ctrl {
                                    Some((cx, cy)) => (2.0 * cur.0 - cx, 2.0 * cur.1 - cy),
                                    None => cur,
                                }
                            } else {
                                cur
                            };
                            (c1, (base.0 + x2, base.1 + y2), (base.0 + x, base.1 + y))
                        };
                        let mut xs = Vec::new();
                        cubic_axis(cur.0, c1.0, c2.0, p.0, &mut |v| xs.push(v));
                        let mut ys = Vec::new();
                        cubic_axis(cur.1, c1.1, c2.1, p.1, &mut |v| ys.push(v));
                        for v in xs { add(&mut bbox, v, cur.1); }
                        for v in ys { add(&mut bbox, cur.0, v); }
                        add(&mut bbox, p.0, p.1);
                        cur = p;
                        ctrl = Some(c2);
                        last = 'C';
                    }
                    'Q' | 'T' => {
                        let (c1, p) = if upper == 'Q' {
                            let (Some(x1), Some(y1), Some(x), Some(y)) =
                                (scan.number(), scan.number(), scan.number(), scan.number())
                            else { break };
                            ((base.0 + x1, base.1 + y1), (base.0 + x, base.1 + y))
                        } else {
                            let (Some(x), Some(y)) = (scan.number(), scan.number()) else { break };
                            let c1 = if matches!(last, 'Q' | 'T') {
                                match ctrl {
                                    Some((cx, cy)) => (2.0 * cur.0 - cx, 2.0 * cur.1 - cy),
                                    None => cur,
                                }
                            } else {
                                cur
                            };
                            (c1, (base.0 + x, base.1 + y))
                        };
                        let mut xs = Vec::new();
                        quad_axis(cur.0, c1.0, p.0, &mut |v| xs.push(v));
                        let mut ys = Vec::new();
                        quad_axis(cur.1, c1.1, p.1, &mut |v| ys.push(v));
                        for v in xs { add(&mut bbox, v, cur.1); }
                        for v in ys { add(&mut bbox, cur.0, v); }
                        add(&mut bbox, p.0, p.1);
                        cur = p;
                        ctrl = Some(c1);
                        last = 'Q';
                    }
                    'A' => {
                        let (Some(rx), Some(ry), Some(rot), Some(large), Some(sweep), Some(x), Some(y)) =
                            (scan.number(), scan.number(), scan.number(), scan.flag(), scan.flag(), scan.number(), scan.number())
                        else { break };
                        let p = (base.0 + x, base.1 + y);
                        for (px, py) in arc_points(cur, rx, ry, rot, large, sweep, p) {
                            add(&mut bbox, px, py);
                        }
                        cur = p;
                        ctrl = None;
                        last = 'A';
                    }
                    _ => return bbox,
                }
            }
            if cmd == 'Z' || cmd == 'z' {
                continue;
            }
            if scan.peek_command().is_none() {
                break;
            }
        }
        bbox
    }

    fn shape_bbox(el: &Element, lookup: &dyn Fn(&str) -> Option<BBox>) -> Option<BBox> {
        let tag = el.tag.as_str();
        match tag {
            "rect" | "image" | "foreignObject" => {
                let x = attr_num(el, "x", 0.0);
                let y = attr_num(el, "y", 0.0);
                let w = attr_num(el, "width", 0.0);
                let h = attr_num(el, "height", 0.0);
                if w <= 0.0 && h <= 0.0 {
                    return None;
                }
                let mut b = BBox::new(x, y);
                b.add(x + w, y + h);
                Some(b)
            }
            "circle" => {
                let cx = attr_num(el, "cx", 0.0);
                let cy = attr_num(el, "cy", 0.0);
                let r = attr_num(el, "r", 0.0);
                if r <= 0.0 {
                    return None;
                }
                let mut b = BBox::new(cx - r, cy - r);
                b.add(cx + r, cy + r);
                Some(b)
            }
            "ellipse" => {
                let cx = attr_num(el, "cx", 0.0);
                let cy = attr_num(el, "cy", 0.0);
                let rx = attr_num(el, "rx", 0.0);
                let ry = attr_num(el, "ry", 0.0);
                if rx <= 0.0 && ry <= 0.0 {
                    return None;
                }
                let mut b = BBox::new(cx - rx, cy - ry);
                b.add(cx + rx, cy + ry);
                Some(b)
            }
            "line" => {
                let mut b = BBox::new(attr_num(el, "x1", 0.0), attr_num(el, "y1", 0.0));
                b.add(attr_num(el, "x2", 0.0), attr_num(el, "y2", 0.0));
                Some(b)
            }
            "polyline" | "polygon" => {
                let nums = number_list(el.attr("points").unwrap_or(""));
                let mut b: Option<BBox> = None;
                let mut i = 0usize;
                while i + 1 < nums.len() {
                    let x = nums[i];
                    let y = nums[i + 1];
                    match b.as_mut() {
                        Some(existing) => existing.add(x, y),
                        None => b = Some(BBox::new(x, y)),
                    }
                    i += 2;
                }
                b
            }
            "path" => el.attr("d").and_then(path_bbox),
            "use" => {
                let href = el
                    .attr("href")
                    .or_else(|| el.attr("xlink:href"))
                    .unwrap_or("");
                let id = href.strip_prefix('#').unwrap_or("");
                let target = lookup(id)?;
                let mut b = target;
                let x = attr_num(el, "x", 0.0);
                let y = attr_num(el, "y", 0.0);
                if x != 0.0 || y != 0.0 {
                    b = b.map(Mat::translate(x, y));
                }
                Some(b)
            }
            _ => None,
        }
    }

    fn skip_subtree(tag: &str) -> bool {
        matches!(
            tag,
            "defs"
                | "mask"
                | "clippath"
                | "lineargradient"
                | "radialgradient"
                | "pattern"
                | "symbol"
                | "filter"
                | "marker"
                | "title"
                | "desc"
                | "metadata"
                | "style"
                | "script"
                | "stop"
        )
    }

    fn collect_ids<'a>(
        el: &'a Element,
        out: &mut std::collections::HashMap<String, &'a Element>,
    ) {
        if let Some(id) = el.attr("id") {
            if !id.is_empty() {
                out.insert(id.to_string(), el);
            }
        }
        for child in &el.children {
            if let HtmlNode::Element(child_el) = child {
                collect_ids(child_el, out);
            }
        }
    }

    fn element_local_bbox<'a>(
        el: &'a Element,
        parent: Mat,
        ids: &std::collections::HashMap<String, &'a Element>,
        depth: usize,
    ) -> Option<BBox> {
        if depth > 16 {
            return None;
        }
        let tag = el.tag.to_ascii_lowercase();
        if skip_subtree(tag.as_str()) {
            return None;
        }
        if el.attr("display").map(|v| v.trim() == "none").unwrap_or(false) {
            return None;
        }
        let own = el.attr("transform").map(parse_transform).unwrap_or_else(Mat::identity);
        let matrix = parent.mul(own);
        let local = match tag.as_str() {
            "g" | "a" | "switch" => {
                let mut acc: Option<BBox> = None;
                for child in &el.children {
                    if let HtmlNode::Element(child_el) = child {
                        if let Some(b) = element_local_bbox(child_el, matrix, ids, depth + 1) {
                            acc = Some(match acc {
                                Some(existing) => existing.union(b),
                                None => b,
                            });
                        }
                    }
                }
                return acc;
            }
            "svg" => {
                let x = attr_num(el, "x", 0.0);
                let y = attr_num(el, "y", 0.0);
                let w = attr_num(el, "width", 0.0);
                let h = attr_num(el, "height", 0.0);
                if w <= 0.0 && h <= 0.0 {
                    return None;
                }
                let mut b = BBox::new(x, y);
                b.add(x + w, y + h);
                return Some(b.map(matrix));
            }
            "use" => {
                let href = el
                    .attr("href")
                    .or_else(|| el.attr("xlink:href"))
                    .unwrap_or("");
                let id = href.strip_prefix('#').unwrap_or("");
                let target = ids.get(id).copied();
                match target {
                    Some(target_el) => {
                        let b = element_local_bbox(target_el, matrix, ids, depth + 1)?;
                        let x = attr_num(el, "x", 0.0);
                        let y = attr_num(el, "y", 0.0);
                        if x != 0.0 || y != 0.0 {
                            b.map(Mat::translate(x, y))
                        } else {
                            b
                        }
                    }
                    None => return None,
                }
            }
            _ => {
                let lookup = |_id: &str| -> Option<BBox> { None };
                let b = shape_bbox(el, &lookup)?;
                b.map(matrix)
            }
        };
        Some(local)
    }

    fn viewport_matrix(
        svg: &Element,
        rect: Rect,
        parent: Mat,
    ) -> (Mat, f64, f64) {
        let vp_w = rect.width.max(1) as f64;
        let vp_h = rect.height.max(1) as f64;
        let origin_x = rect.x as f64;
        let origin_y = rect.y as f64;
        if let Some(view_box) = svg.attr("viewBox").or_else(|| svg.attr("viewbox")) {
            let nums = number_list(view_box);
            if nums.len() >= 4 && nums[2] > 0.0 && nums[3] > 0.0 {
                let (min_x, min_y, vb_w, vb_h) = (nums[0], nums[1], nums[2], nums[3]);
                let par = svg.attr("preserveAspectRatio").unwrap_or("xMidYMid meet");
                let tokens: Vec<&str> = par.split_whitespace().collect();
                if tokens.first().copied() == Some("none") {
                    let sx = vp_w / vb_w;
                    let sy = vp_h / vb_h;
                    let m = parent.mul(Mat::translate(origin_x, origin_y)).mul(Mat {
                        a: sx,
                        b: 0.0,
                        c: 0.0,
                        d: sy,
                        e: -min_x * sx,
                        f: -min_y * sy,
                    });
                    return (m, vp_w, vp_h);
                }
                let slice = tokens.iter().any(|t| *t == "slice");
                let sx = vp_w / vb_w;
                let sy = vp_h / vb_h;
                let scale = if slice { sx.max(sy) } else { sx.min(sy) };
                let align = tokens.first().copied().unwrap_or("xMidYMid");
                let tx = if align.starts_with("xMin") {
                    0.0
                } else if align.starts_with("xMax") {
                    vp_w - vb_w * scale
                } else {
                    (vp_w - vb_w * scale) / 2.0
                };
                let ty = if align.ends_with("YMin") && align.len() >= 4 {
                    0.0
                } else if align.ends_with("YMax") {
                    vp_h - vb_h * scale
                } else {
                    (vp_h - vb_h * scale) / 2.0
                };
                let m = parent.mul(Mat {
                    a: scale,
                    b: 0.0,
                    c: 0.0,
                    d: scale,
                    e: origin_x + tx - min_x * scale,
                    f: origin_y + ty - min_y * scale,
                });
                return (m, vb_w, vb_h);
            }
        }
        (parent.mul(Mat::translate(origin_x, origin_y)), vp_w, vp_h)
    }

    /// Record a box for every rendered descendant of the `<svg>` element.
    pub(super) fn record_svg_subtree_boxes(
        layout: &super::Layout,
        svg: &Element,
        svg_style: &super::ComputedStyle,
        ancestors: &[&Element],
        rect: Rect,
        recorder: &BoxRecorder,
    ) {
        // A root transform on the svg element itself applies to the subtree.
        let root = svg
            .attr("transform")
            .map(parse_transform)
            .unwrap_or_else(Mat::identity);
        let (matrix, _vb_w, _vb_h) = viewport_matrix(svg, rect, root);
        let mut ids: std::collections::HashMap<String, &Element> = std::collections::HashMap::new();
        collect_ids(svg, &mut ids);
        fn walk<'a>(
            layout: &super::Layout,
            el: &'a Element,
            parent: Mat,
            chain: &[&'a Element],
            parent_style: &super::ComputedStyle,
            ids: &std::collections::HashMap<String, &'a Element>,
            recorder: &BoxRecorder,
            depth: usize,
        ) {
            if depth > 16 {
                return;
            }
            let tag = el.tag.to_ascii_lowercase();
            if skip_subtree(tag.as_str()) {
                return;
            }
            if el.attr("display").map(|v| v.trim() == "none").unwrap_or(false) {
                return;
            }
            let computed = layout.style_for(el, chain, parent_style);
            if computed.display == super::Display::None {
                return;
            }
            let own = el.attr("transform").map(parse_transform).unwrap_or_else(Mat::identity);
            let matrix = parent.mul(own);
            if let Some(b) = element_local_bbox(el, parent, ids, depth) {
                let x0 = b.min_x.round() as i32;
                let y0 = b.min_y.round() as i32;
                let x1 = b.max_x.round() as i32;
                let y1 = b.max_y.round() as i32;
                recorder.record_key(
                    el as *const Element as usize,
                    Rect::new(x0, y0, (x1 - x0).max(0), (y1 - y0).max(0)),
                );
            }
            if matches!(tag.as_str(), "g" | "a" | "switch" | "svg") {
                let inner = if tag == "svg" {
                    let x = attr_num(el, "x", 0.0);
                    let y = attr_num(el, "y", 0.0);
                    let w = attr_num(el, "width", 0.0);
                    let h = attr_num(el, "height", 0.0);
                    if w > 0.0 && h > 0.0 {
                        let (px, py) = matrix.point(x, y);
                        let (qx, qy) = matrix.point(x + w, y + h);
                        let r = Rect::new(
                            px.round() as i32,
                            py.round() as i32,
                            (qx - px).abs().round().max(1.0) as i32,
                            (qy - py).abs().round().max(1.0) as i32,
                        );
                        viewport_matrix(el, r, Mat::identity()).0
                    } else {
                        matrix
                    }
                } else {
                    matrix
                };
                let mut child_chain = chain.to_vec();
                child_chain.push(el);
                for child in &el.children {
                    if let HtmlNode::Element(child_el) = child {
                        walk(
                            layout,
                            child_el,
                            inner,
                            &child_chain,
                            &computed,
                            ids,
                            recorder,
                            depth + 1,
                        );
                    }
                }
            }
        }
        let svg_chain: Vec<&Element> = ancestors.to_vec();
        for child in &svg.children {
            if let HtmlNode::Element(child_el) = child {
                walk(
                    layout,
                    child_el,
                    matrix,
                    &svg_chain,
                    svg_style,
                    &ids,
                    recorder,
                    0,
                );
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::css::{PseudoElement, StyleSheet};
    use jawn_web_text::html::parse;

    fn scene_text_nodes(scene: &Scene) -> Vec<(Rect, String, Color, i32)> {
        let mut out = Vec::new();
        for (_, node) in scene.nodes() {
            if let jawn_ui::Paint::Text { text, scale } = &node.paint {
                out.push((node.bounds, text.clone(), node.color, *scale));
            }
        }
        out
    }

    fn first_element_mut(nodes: &mut [jawn_web_text::html::Node]) -> &mut jawn_web_text::html::Element {
        for node in nodes {
            if let jawn_web_text::html::Node::Element(element) = node {
                return element;
            }
        }
        panic!("no element in the document");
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
    fn long_cjk_words_break_between_ideographs() {
        let document = parse("<p>中中中中中中</p>");
        let sheet = StyleSheet::parse("p { margin: 0; padding: 0; }");
        let scene = render_scene(&document, &sheet, 20, 60);
        let texts = scene_text_nodes(&scene);
        assert!(texts.len() >= 2, "expected a break, got {texts:?}");
        let ys: Vec<i32> = texts.iter().map(|(rect, ..)| rect.y).collect();
        assert!(ys.iter().max() > ys.iter().min(), "expected a second line");
    }

    #[test]
    fn percentage_padding_insets_the_content() {
        let document = parse("<div class=\"box\"><div class=\"inner\"></div></div>");
        let sheet = StyleSheet::parse(
            ".box { padding: 10%; background: #ff0000; } \
             .inner { height: 4px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        // 10% of 40 = 4px padding on every side; the inner block starts there.
        assert_eq!(frame.pixel(3, 4), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(4, 4), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(36, 4), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn percentage_margin_shifts_the_box() {
        let document = parse("<div class=\"m\"></div>");
        let sheet = StyleSheet::parse(
            ".m { margin-left: 25%; height: 4px; background: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(9, 0), Color::WHITE);
        assert_eq!(frame.pixel(10, 0), Color::rgba(0, 0, 255, 255));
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
    fn outline_paints_outside_the_border_box_at_its_offset() {
        let document = parse("<div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".b { width: 10px; height: 8px; margin: 4px; background: #ff0000; \
                  outline: 2px solid #0000ff; outline-offset: 1px; }",
        );
        let frame = render_frame(&document, &sheet, 30, 30);
        let blue = Color::rgba(0, 0, 255, 255);
        let red = Color::rgba(255, 0, 0, 255);
        assert_eq!(frame.pixel(1, 1), blue, "outline top-left corner");
        assert_eq!(frame.pixel(14, 1), blue, "outline top strip");
        assert_eq!(frame.pixel(1, 12), blue, "outline left strip");
        assert_eq!(frame.pixel(5, 3), Color::WHITE, "outline-offset gap");
        assert_eq!(frame.pixel(5, 4), red, "box fills inside the outline");
        assert_eq!(frame.pixel(5, 0), Color::WHITE, "outside the outline");
        assert_eq!(frame.pixel(17, 1), Color::WHITE, "outline stops at its width");

        let sheet = StyleSheet::parse(
            ".b { width: 10px; height: 8px; margin: 4px; background: #ff0000; \
                  outline: 2px solid #0000ff; outline-style: none; }",
        );
        let frame = render_frame(&document, &sheet, 30, 30);
        assert_eq!(frame.pixel(1, 1), Color::WHITE, "outline-style none paints nothing");
    }

    #[test]
    fn grid_justify_items_and_justify_self_align_items_horizontally() {
        let document = parse(
            "<div class=\"grid\"><div class=\"c\"></div><div class=\"e\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 30px; justify-items: center; } \
             .c { width: 10px; height: 4px; background: #ff0000; justify-self: end; } \
             .e { width: 10px; height: 4px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        let red = Color::rgba(255, 0, 0, 255);
        let green = Color::rgba(0, 255, 0, 255);
        assert_eq!(frame.pixel(19, 0), Color::WHITE, "end leaves the left side empty");
        assert_eq!(frame.pixel(20, 0), red, "justify-self end starts at 30 - 10");
        assert_eq!(frame.pixel(29, 0), red);
        assert_eq!(frame.pixel(9, 4), Color::WHITE);
        assert_eq!(frame.pixel(10, 4), green, "justify-items center is (30 - 10) / 2");
        assert_eq!(frame.pixel(19, 4), green);
        assert_eq!(frame.pixel(20, 4), Color::WHITE);

        // justify-self overrides the container default on both sides.
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 30px; justify-items: end; } \
             .c { width: 10px; height: 4px; background: #ff0000; justify-self: start; } \
             .e { width: 10px; height: 4px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(0, 0), red, "justify-self start overrides end");
        assert_eq!(frame.pixel(10, 0), Color::WHITE);
        assert_eq!(frame.pixel(20, 4), green, "container justify-items end applies");
    }

    #[test]
    fn text_overflow_ellipsis_truncates_the_line_and_clip_keeps_it() {
        let document = parse("<div class=\"o\">abcdefghij</div>");
        let sheet = StyleSheet::parse(
            ".o { width: 26px; height: 10px; overflow: hidden; white-space: nowrap; \
                  text-overflow: ellipsis; }",
        );
        let scene = render_scene(&document, &sheet, 40, 20);
        let texts = scene_text_nodes(&scene);
        let joined: String = texts.iter().map(|(_, text, _, _)| text.as_str()).collect();
        assert!(
            joined.ends_with('\u{2026}'),
            "line ends with an ellipsis: {joined}"
        );
        assert_ne!(joined, "abcdefghij");
        let total: i32 = texts.iter().map(|(rect, _, _, _)| rect.width).sum();
        assert!(total <= 26, "ellipsized line fits the box: {total}");

        let sheet = StyleSheet::parse(
            ".o { width: 26px; height: 10px; overflow: hidden; white-space: nowrap; \
                  text-overflow: clip; }",
        );
        let scene = render_scene(&document, &sheet, 40, 20);
        let joined: String = scene_text_nodes(&scene)
            .iter()
            .map(|(_, text, _, _)| text.as_str())
            .collect();
        assert_eq!(joined, "abcdefghij", "clip keeps the full text");

        let sheet = StyleSheet::parse(
            ".o { width: 26px; height: 10px; white-space: nowrap; text-overflow: ellipsis; }",
        );
        let scene = render_scene(&document, &sheet, 40, 20);
        let joined: String = scene_text_nodes(&scene)
            .iter()
            .map(|(_, text, _, _)| text.as_str())
            .collect();
        assert_eq!(joined, "abcdefghij", "ellipsis requires overflow clipping");
    }

    #[test]
    fn per_corner_border_radius_rounds_each_corner() {
        let document = parse("<div class=\"box\"></div>");
        let red = Color::rgba(255, 0, 0, 255);
        let sheet = StyleSheet::parse(
            ".box { width: 12px; height: 12px; background: #ff0000; border-radius: 4px 0 0 0; }",
        );
        let frame = render_frame(&document, &sheet, 14, 14);
        assert_ne!(frame.pixel(0, 0), red, "top-left is rounded");
        assert_eq!(frame.pixel(11, 0), red, "top-right stays square");
        assert_eq!(frame.pixel(0, 11), red, "bottom-left stays square");
        assert_eq!(frame.pixel(11, 11), red, "bottom-right stays square");
        assert_eq!(frame.pixel(6, 6), red);

        let sheet = StyleSheet::parse(
            ".box { width: 12px; height: 12px; background: #ff0000; \
                    border-top-right-radius: 4px; border-bottom-left-radius: 4px; }",
        );
        let frame = render_frame(&document, &sheet, 14, 14);
        assert_eq!(frame.pixel(0, 0), red, "top-left stays square");
        assert_ne!(frame.pixel(11, 0), red, "top-right is rounded");
        assert_ne!(frame.pixel(0, 11), red, "bottom-left is rounded");
        assert_eq!(frame.pixel(11, 11), red, "bottom-right stays square");
    }

    #[test]
    fn overflow_axes_clip_and_scroll_independently() {
        let document = parse("<div class=\"frame\"><div class=\"big\"></div></div>");
        let red = Color::rgba(255, 0, 0, 255);
        let sheet = StyleSheet::parse(
            ".frame { width: 10px; height: 8px; overflow-x: hidden; overflow-y: visible; } \
             .big { width: 30px; height: 30px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(20, 2), Color::WHITE, "x is clipped");
        assert_eq!(frame.pixel(2, 20), red, "y is not clipped");

        let sheet = StyleSheet::parse(
            ".frame { width: 10px; height: 8px; overflow-x: visible; overflow-y: hidden; } \
             .big { width: 30px; height: 30px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(20, 2), red, "x is not clipped");
        assert_eq!(frame.pixel(2, 20), Color::WHITE, "y is clipped");

        let sheet = StyleSheet::parse(
            ".frame { width: 20px; height: 10px; overflow-x: scroll; overflow-y: visible; } \
             .big { width: 30px; height: 4px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 24, 16);
        assert_eq!(
            frame.pixel(2, 6),
            Color::rgba(128, 128, 128, 255),
            "horizontal scrollbar thumb at the bottom"
        );
        assert_eq!(
            frame.pixel(18, 6),
            Color::rgba(192, 192, 192, 255),
            "horizontal track after the thumb"
        );
        assert_eq!(frame.pixel(17, 5), Color::WHITE, "no vertical scrollbar");
    }

    #[test]
    fn scroll_offset_shifts_clipped_children_and_clamps() {
        let mut document = parse(
            "<div class=\"sc\"><div class=\"big\"><div class=\"a\"></div><div class=\"b\"></div></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".sc { width: 10px; height: 8px; overflow: hidden; } \
             .big { display: flex; width: 30px; height: 8px; } \
             .a { width: 10px; height: 8px; background: #ff0000; } \
             .b { width: 20px; height: 8px; background: #0000ff; }",
        );
        let red = Color::rgba(255, 0, 0, 255);
        let blue = Color::rgba(0, 0, 255, 255);
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(frame.pixel(2, 2), red);
        assert_eq!(frame.pixel(15, 2), Color::WHITE, "content is clipped at 10px");

        first_element_mut(&mut document.children).scroll_left = 10;
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(frame.pixel(2, 2), blue, "scrollLeft moved the flex row left");

        first_element_mut(&mut document.children).scroll_left = 999;
        let boxes = layout_element_boxes(&document, &sheet, 20, 20);
        let sc_box = boxes.iter().find(|b| b.path == vec![0]).unwrap();
        assert_eq!(sc_box.scroll_width, 30);
        assert_eq!(sc_box.scroll_height, 8);
        let big = boxes.iter().find(|b| b.path == vec![0, 0]).unwrap();
        assert_eq!(big.x, -20, "clamped to scrollWidth - clientWidth");

        let mut document = parse(
            "<div class=\"sc\"><div class=\"top\"></div><div class=\"bot\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".sc { width: 10px; height: 8px; overflow-x: hidden; overflow-y: auto; } \
             .top { width: 10px; height: 8px; background: #ff0000; } \
             .bot { width: 10px; height: 8px; background: #0000ff; }",
        );
        first_element_mut(&mut document.children).scroll_top = 8;
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(frame.pixel(2, 2), blue, "scrollTop moved the second row up");
        assert_eq!(frame.pixel(2, 6), blue);
    }

    #[test]
    fn overflow_clip_clips_without_scrolling_and_hidden_scrolls() {
        let red = Color::rgba(255, 0, 0, 255);
        let mut document = parse("<div class=\"sc\"><div class=\"big\"></div></div>");
        let sheet = StyleSheet::parse(
            ".sc { width: 10px; height: 8px; overflow: clip; } \
             .big { width: 30px; height: 30px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(2, 2), red);
        assert_eq!(frame.pixel(20, 2), Color::WHITE, "clip clips x");
        assert_eq!(frame.pixel(2, 20), Color::WHITE, "clip clips y");
        first_element_mut(&mut document.children).scroll_left = 5;
        let boxes = layout_element_boxes(&document, &sheet, 40, 40);
        let big = boxes.iter().find(|b| b.path == vec![0, 0]).unwrap();
        assert_eq!(big.x, 0, "overflow: clip is not a scroll container");

        let mut document = parse("<div class=\"sc\"><div class=\"big\"></div></div>");
        let sheet = StyleSheet::parse(
            ".sc { width: 10px; height: 8px; overflow: hidden; } \
             .big { width: 30px; height: 30px; background: #ff0000; }",
        );
        first_element_mut(&mut document.children).scroll_left = 5;
        let boxes = layout_element_boxes(&document, &sheet, 40, 40);
        let big = boxes.iter().find(|b| b.path == vec![0, 0]).unwrap();
        assert_eq!(big.x, -5, "overflow: hidden scrolls programmatically");
    }

    #[test]
    fn aspect_ratio_derives_height_from_width() {
        let document = parse("<div class=\"a\"></div>");
        let sheet = StyleSheet::parse(
            ".a { width: 20px; background: #ff0000; aspect-ratio: 2 / 1; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(5, 9), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(5, 10), Color::WHITE, "20px wide at 2:1 is 10px tall");

        // Auto width fills the containing block and the ratio derives height.
        let sheet = StyleSheet::parse(
            ".a { background: #0000ff; aspect-ratio: 4 / 1; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(35, 9), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(35, 10), Color::WHITE, "40px wide at 4:1 is 10px tall");

        // `border-box` includes padding in the ratio box.
        let sheet = StyleSheet::parse(
            ".a { box-sizing: border-box; width: 20px; padding: 2px; \
                   background: #ff0000; aspect-ratio: 2 / 1; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(5, 9), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(5, 10), Color::WHITE, "border box is 10px tall");

        // An explicit height wins over the ratio.
        let sheet = StyleSheet::parse(
            ".a { width: 20px; height: 4px; background: #ff0000; aspect-ratio: 2 / 1; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(5, 4), Color::WHITE, "height: 4px overrides the ratio");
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
    fn flex_row_places_items_with_gap() {
        let document = parse(
            "<div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex; gap: 4px; } \
             .a { width: 10px; height: 8px; background: #ff0000; } \
             .b { width: 20px; height: 8px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 60, 30);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(9, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(10, 0), Color::WHITE, "gap between items");
        assert_eq!(frame.pixel(14, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(33, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(34, 0), Color::WHITE);
        assert_eq!(document_height(&document, &sheet, 60), 8);
    }

    #[test]
    fn flex_grow_shares_free_space() {
        let document = parse(
            "<div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex } \
             .a { flex: 1; height: 8px; background: #ff0000; } \
             .b { flex: 1; height: 8px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(19, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(39, 0), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn flex_shrink_fits_overflowing_items() {
        let document = parse(
            "<div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex } \
             .a { width: 30px; height: 8px; background: #ff0000; } \
             .b { width: 30px; height: 8px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(19, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(39, 0), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn flex_row_intrinsic_width_sums_its_items() {
        let document = parse(
            "<div class=\"row\"><div class=\"buttons\"><div class=\"btn\"></div><div class=\"btn\"></div><div class=\"btn\"></div></div><div class=\"fill\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex; width: 100px; height: 10px; } \
             .buttons { display: flex; flex: 0 0 auto; } \
             .btn { width: 20px; height: 10px; background: #ff0000; } \
             .fill { flex: 1 1 auto; height: 10px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 120, 20);
        // The nested flex row is as wide as its three 20px buttons, so the
        // growing tile starts at 60 rather than at 20.
        assert_eq!(frame.pixel(59, 5), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(60, 5), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(99, 5), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(100, 5), Color::WHITE);
    }

    #[test]
    fn justify_content_center_and_space_between() {
        let document = parse(
            "<div class=\"c\"><div class=\"a\"></div></div><div class=\"s\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".c { display: flex; justify-content: center } \
             .s { display: flex; justify-content: space-between } \
             .a { width: 10px; height: 8px; background: #ff0000; } \
             .b { width: 10px; height: 8px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(14, 0), Color::WHITE);
        assert_eq!(frame.pixel(15, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(24, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(25, 0), Color::WHITE);
        // The second row starts below the centered item's 8px height.
        assert_eq!(frame.pixel(0, 8), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(10, 8), Color::WHITE);
        assert_eq!(frame.pixel(30, 8), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn align_items_center_and_stretch_on_a_row() {
        let document = parse(
            "<div class=\"c\"><div class=\"a\"></div></div><div class=\"s\"><div class=\"g\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".c { display: flex; height: 20px; align-items: center } \
             .s { display: flex; height: 20px } \
             .a { width: 10px; height: 8px; background: #ff0000; } \
             .g { width: 10px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 50);
        assert_eq!(frame.pixel(0, 5), Color::WHITE);
        assert_eq!(frame.pixel(0, 6), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 13), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 14), Color::WHITE);
        // The second container stretches an item with no height to its 20px.
        assert_eq!(frame.pixel(0, 20), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 39), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 40), Color::WHITE);
    }

    #[test]
    fn row_reverse_mirrors_item_positions() {
        let document = parse(
            "<div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex; flex-direction: row-reverse } \
             .a { width: 10px; height: 8px; background: #ff0000; } \
             .b { width: 20px; height: 8px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(9, 0), Color::WHITE);
        assert_eq!(frame.pixel(10, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(29, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(30, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(39, 0), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn flex_wrap_breaks_items_onto_new_lines() {
        let document = parse(
            "<div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex; flex-wrap: wrap; row-gap: 2px } \
             .a { width: 30px; height: 10px; background: #ff0000; } \
             .b { width: 30px; height: 10px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        // Each 30px item needs its own line in the 40px container.
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(29, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(30, 0), Color::WHITE);
        assert_eq!(frame.pixel(0, 12), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(29, 12), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 10), Color::WHITE, "row-gap between lines");
        assert_eq!(document_height(&document, &sheet, 40), 22);
    }

    #[test]
    fn flex_wrap_reverse_stacks_the_last_line_on_top() {
        let document = parse(
            "<div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex; flex-wrap: wrap-reverse } \
             .a { width: 30px; height: 10px; background: #ff0000; } \
             .b { width: 30px; height: 10px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 9), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 10), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 19), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 20), Color::WHITE);
    }

    #[test]
    fn flex_nowrap_keeps_one_line_and_shrinks_items() {
        let document = parse(
            "<div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex } \
             .a { width: 30px; height: 10px; background: #ff0000; } \
             .b { width: 30px; height: 10px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(19, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(39, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 10), Color::WHITE, "no second line without wrap");
        assert_eq!(document_height(&document, &sheet, 40), 10);
    }

    #[test]
    fn flex_wrap_centers_items_within_their_line() {
        let document = parse(
            "<div class=\"row\"><div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex; flex-wrap: wrap; align-items: flex-start } \
             .a { width: 25px; height: 6px; background: #ff0000; } \
             .b { width: 25px; height: 12px; background: #00ff00; } \
             .c { width: 25px; height: 6px; background: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 50, 40);
        // Line 1 holds .a + .b (25 + 25), so .c starts a second line at y = 12.
        assert_eq!(frame.pixel(0, 6), Color::WHITE, "flex-start keeps .a short");
        assert_eq!(frame.pixel(25, 11), Color::rgba(0, 255, 0, 255), ".b sets the line height");
        assert_eq!(frame.pixel(0, 12), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(0, 17), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(0, 18), Color::WHITE);
        assert_eq!(document_height(&document, &sheet, 50), 18);
    }

    #[test]
    fn flex_column_stacks_with_gap_and_centers_items() {
        let document = parse(
            "<div class=\"col\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".col { display: flex; flex-direction: column; gap: 4px; align-items: center } \
             .a { width: 10px; height: 8px; background: #ff0000; } \
             .b { width: 20px; height: 8px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(14, 0), Color::WHITE);
        assert_eq!(frame.pixel(15, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(24, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(25, 0), Color::WHITE);
        assert_eq!(frame.pixel(0, 12), Color::WHITE);
        assert_eq!(frame.pixel(10, 12), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(29, 12), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(30, 12), Color::WHITE);
        assert_eq!(document_height(&document, &sheet, 40), 20);
    }

    #[test]
    fn percent_and_calc_height_resolve_against_static_parent() {
        // Job 00000495: a static parent with a definite height is the
        // percentage basis, not only a positioned ancestor.
        let document = parse(
            "<div class=\"p\"><div class=\"c\"></div></div><div class=\"p\"><div class=\"d\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".p { height: 40px; width: 20px; } \
             .c { height: calc(100% - 10px); background: #ff0000; } \
             .d { height: 50%; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 30, 90);
        assert_eq!(frame.pixel(5, 29), Color::rgba(255, 0, 0, 255), "calc(100% - 10px) of 40px");
        assert_eq!(frame.pixel(5, 30), Color::WHITE);
        assert_eq!(frame.pixel(5, 59), Color::rgba(0, 255, 0, 255), "50% of 40px in second parent");
        assert_eq!(frame.pixel(5, 60), Color::WHITE);
    }

    #[test]
    fn contents_children_are_promoted_in_flex_and_grid() {
        // Job 00000635: a display:contents wrapper inside a flex/grid
        // container contributes its children as items of the container,
        // in source order, instead of becoming one item itself.
        let document = parse(
            "<div class=\"row\"><div class=\"a\"></div><div class=\"wrap\"><div class=\"b\"></div><div class=\"c\"></div></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex; } \
             .wrap { display: contents; } \
             .a { width: 10px; height: 8px; background: #ff0000; } \
             .b { width: 10px; height: 8px; background: #00ff00; } \
             .c { width: 10px; height: 8px; background: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(5, 4), Color::rgba(255, 0, 0, 255), "first item");
        assert_eq!(frame.pixel(15, 4), Color::rgba(0, 255, 0, 255), "promoted wrapper child");
        assert_eq!(frame.pixel(25, 4), Color::rgba(0, 0, 255, 255), "second promoted child");

        let document = parse(
            "<div class=\"g\"><div class=\"wrap\"><div class=\"b\"></div><div class=\"c\"></div></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".g { display: grid; grid-template-columns: 20px 20px; } \
             .wrap { display: contents; } \
             .b { height: 8px; background: #00ff00; } \
             .c { height: 8px; background: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(10, 4), Color::rgba(0, 255, 0, 255), "grid cell one");
        assert_eq!(frame.pixel(30, 4), Color::rgba(0, 0, 255, 255), "grid cell two");

        // Text inside a contents wrapper becomes an anonymous flex item.
        let document = parse("<div class=\"row\"><div class=\"a\"></div><div class=\"wrap\">Hi</div></div>");
        let sheet = StyleSheet::parse(
            ".row { display: flex; } .wrap { display: contents; } \
             .a { width: 10px; height: 8px; background: #ff0000; }",
        );
        let scene = render_scene(&document, &sheet, 60, 30);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Hi");
        assert_eq!(texts[0].0.x, 10, "promoted text after the 10px item");
    }

    #[test]
    fn flex_item_percent_height_is_not_stretched() {
        // Job 00000495 in a flex row: height:50% resolves against the
        // container's definite height and is not treated as auto/stretch.
        let document = parse("<div class=\"row\"><div class=\"a\"></div></div>");
        let sheet = StyleSheet::parse(
            ".row { display: flex; height: 40px; } \
             .a { width: 10px; height: 50%; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 30, 50);
        assert_eq!(frame.pixel(5, 19), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(5, 25), Color::WHITE);
    }

    #[test]
    fn flex_column_grows_items_in_a_definite_height() {
        let document = parse(
            "<div class=\"col\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".col { display: flex; flex-direction: column; height: 30px } \
             .a { flex: 1; background: #ff0000; } \
             .b { flex: 2; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(39, 9), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(39, 10), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(39, 29), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn flex_column_justify_end_offsets_the_stack() {
        let document = parse("<div class=\"col\"><div class=\"a\"></div></div>");
        let sheet = StyleSheet::parse(
            ".col { display: flex; flex-direction: column; height: 30px; justify-content: flex-end } \
             .a { width: 10px; height: 8px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(5, 21), Color::WHITE);
        assert_eq!(frame.pixel(5, 22), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(5, 29), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn flex_text_children_become_anonymous_items() {
        let document = parse("<div class=\"row\"><div class=\"box\"></div>Hi</div>");
        let sheet = StyleSheet::parse(
            ".row { display: flex } .box { width: 10px; height: 8px; background: #ff0000 }",
        );
        let scene = render_scene(&document, &sheet, 60, 30);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Hi");
        assert_eq!(texts[0].0.x, 10);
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

    #[test]
    fn inline_span_paints_background_border_and_padding() {
        let document = parse("<p><span class=\"hl\">X</span></p>");
        let sheet = StyleSheet::parse(".hl { background: #ff0000; border: 2px solid #0000ff; }");
        let frame = render_frame(&document, &sheet, 40, 20);
        let width = jawn_ui::text_size("X", 1).0;
        assert_eq!(frame.pixel(0, 7), Color::rgba(255, 0, 0, 255), "background behind text");
        assert_eq!(frame.pixel(width + 1, 7), Color::rgba(0, 0, 255, 255), "right border");
        assert_eq!(frame.pixel(width + 4, 7), Color::WHITE, "outside the span");
    }

    #[test]
    fn nested_inline_spans_paint_outer_first_and_padding_extends_the_box() {
        let document =
            parse("<p><span class=\"outer\">A<span class=\"inner\">B</span></span></p>");
        let sheet = StyleSheet::parse(
            ".outer { background: #ff0000; padding: 0 2px; } .inner { background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 60, 20);
        let a = jawn_ui::text_size("A", 1).0;
        let b = jawn_ui::text_size("B", 1).0;
        assert_eq!(frame.pixel(0, 7), Color::rgba(255, 0, 0, 255), "outer padding box");
        assert_eq!(frame.pixel(a, 7), Color::rgba(0, 255, 0, 255), "inner over outer");
        assert_eq!(frame.pixel(a + b + 1, 7), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(a + b + 2, 7), Color::WHITE);
    }

    #[test]
    fn inline_block_sits_on_the_line_as_an_atomic_box() {
        let document = parse("<p>a<span class=\"b\">B</span>c</p>");
        let sheet = StyleSheet::parse(
            ".b { display: inline-block; padding: 1px; border: 1px solid #0000ff; background: #ff0000; }",
        );
        let scene = render_scene(&document, &sheet, 60, 20);
        let frame = render_frame(&document, &sheet, 60, 20);
        let a = jawn_ui::text_size("a", 1).0;
        let b = jawn_ui::text_size("B", 1).0;
        let block_width = b + 4;
        assert_eq!(frame.pixel(a, 0), Color::rgba(0, 0, 255, 255), "box border");
        assert_eq!(frame.pixel(a + 1, 1), Color::rgba(255, 0, 0, 255), "box background");
        let texts = scene_text_nodes(&scene);
        let c = texts.iter().find(|(_, text, ..)| text == "c").expect("c drawn");
        assert_eq!(c.0.x, a + block_width, "text after the atomic box");
    }

    #[test]
    fn inline_block_uses_declared_width_and_clamps_to_the_line() {
        let document = parse("<p><span class=\"b\"></span></p>");
        let sheet = StyleSheet::parse(
            ".b { display: inline-block; width: 20px; height: 6px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(19, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 0), Color::WHITE);
    }

    #[test]
    fn float_left_pushes_following_text_to_the_right() {
        let document = parse("<div class=\"f\"></div>Hello");
        let sheet = StyleSheet::parse(
            ".f { float: left; width: 20px; height: 20px; background: #ff0000; }",
        );
        let scene = render_scene(&document, &sheet, 60, 30);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Hello");
        assert!(texts[0].0.x >= 20, "text sits beside the float: {:?}", texts[0].0);
        let frame = render_frame(&document, &sheet, 60, 30);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(19, 5), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 15), Color::WHITE);
    }

    #[test]
    fn float_right_sits_at_the_right_edge_and_text_wraps_left() {
        let document = parse("<div class=\"f\"></div>Hello");
        let sheet = StyleSheet::parse(
            ".f { float: right; width: 10px; height: 12px; background: #0000ff; }",
        );
        let scene = render_scene(&document, &sheet, 50, 30);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert!(texts[0].0.x < 10, "text stays on the left: {:?}", texts[0].0);
        let frame = render_frame(&document, &sheet, 50, 30);
        assert_eq!(frame.pixel(40, 0), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(49, 0), Color::rgba(0, 0, 255, 255));
    }

    #[test]
    fn two_left_floats_sit_side_by_side_and_wrap_onto_a_new_line() {
        let document = parse("<div class=\"a\"></div><div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".a { float: left; width: 10px; height: 10px; background: #ff0000; } \
             .b { float: left; width: 10px; height: 10px; background: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(10, 0), Color::rgba(0, 0, 255, 255));

        let narrow = render_frame(&document, &sheet, 15, 30);
        assert_eq!(narrow.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(narrow.pixel(0, 10), Color::rgba(0, 0, 255, 255));
    }

    #[test]
    fn clear_both_moves_the_next_block_below_the_float() {
        let document = parse("<div class=\"f\"></div><div class=\"c\">Hi</div>");
        let sheet = StyleSheet::parse(
            ".f { float: left; width: 10px; height: 12px; background: #ff0000; } \
             .c { clear: both; height: 6px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(0, 11), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 13), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(20, 11), Color::WHITE);
        let scene = render_scene(&document, &sheet, 40, 40);
        let texts = scene_text_nodes(&scene);
        assert!(texts[0].0.y >= 12, "text clears the float: {:?}", texts[0].0);
    }

    #[test]
    fn replaced_elements_paint_boxes_from_attributes_and_alt_text() {
        let document = parse("<img width=\"20\" height=\"10\" alt=\"Logo\">");
        let sheet = StyleSheet::parse("img { background: #ff0000; }");
        let scene = render_scene(&document, &sheet, 40, 30);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Log");
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(0, 0), Color::BLACK, "alt text paints over the box");
        assert_eq!(frame.pixel(19, 9), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 0), Color::WHITE);
        assert_eq!(frame.pixel(0, 10), Color::WHITE);

        // CSS width wins over the width attribute.
        let document = parse("<img id=\"x\" width=\"20\" height=\"10\">");
        let sheet = StyleSheet::parse("#x { background: #00ff00; width: 8px; }");
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(7, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(8, 0), Color::WHITE);
    }

    #[test]
    fn replaced_default_sizes_and_canvas_iframe_boxes() {
        let document = parse("<img>");
        let sheet = StyleSheet::parse("img { background: #ff0000; }");
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(15, 15), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(16, 0), Color::WHITE);

        let document = parse(
            "<canvas width=\"30\" height=\"12\"></canvas><iframe width=\"20\" height=\"8\"></iframe>",
        );
        let sheet = StyleSheet::parse(
            "canvas { background: #00ff00; } iframe { background: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 60, 30);
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(29, 11), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(30, 0), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(49, 7), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(30, 8), Color::WHITE);
    }

    #[test]
    fn auto_width_img_with_definite_height_uses_its_intrinsic_ratio() {
        let document = parse("<img class=\"pic\" width=\"10\" height=\"10\" alt=\"\">");
        let sheet = StyleSheet::parse(".pic { width: auto; height: 20px; background: #ff0000; }");
        let frame = render_frame(&document, &sheet, 60, 30);
        assert_eq!(frame.pixel(19, 19), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 0), Color::WHITE);
    }

    #[test]
    fn image_scales_height_from_its_attribute_aspect_ratio() {
        let document = parse("<img class=\"pic\" width=\"20\" height=\"10\" alt=\"\">");
        let sheet = StyleSheet::parse(".pic { width: 40px; background: #ff0000; }");
        let frame = render_frame(&document, &sheet, 60, 40);
        assert_eq!(frame.pixel(39, 19), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(40, 0), Color::WHITE);
        assert_eq!(frame.pixel(0, 20), Color::WHITE);
        assert_eq!(document_height(&document, &sheet, 60), 20);
    }

    #[test]
    fn image_css_height_wins_over_the_attribute_aspect_ratio() {
        let document = parse("<img class=\"pic\" width=\"20\" height=\"10\" alt=\"\">");
        let sheet = StyleSheet::parse(".pic { width: 40px; height: 10px; background: #ff0000; }");
        assert_eq!(document_height(&document, &sheet, 60), 10);
    }

    #[test]
    fn image_alt_text_is_truncated_to_the_content_box() {
        let document = parse("<img class=\"pic\" width=\"60\" height=\"20\" alt=\"Hello world\">");
        let sheet = StyleSheet::parse(".pic { color: #00ff00; background: #000000; }");
        let scene = render_scene(&document, &sheet, 80, 30);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert!(texts[0].1.starts_with("Hello"), "{}", texts[0].1);
        assert!(texts[0].0.right() <= 60, "{}", texts[0].1);

        let narrow = parse("<img class=\"pic\" width=\"20\" height=\"20\" alt=\"Hello world\">");
        let scene = render_scene(&narrow, &sheet, 80, 30);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert!(texts[0].1.len() < "Hello world".len());
        assert!(texts[0].0.right() <= 20, "{}", texts[0].1);

        let empty = parse("<img class=\"pic\" width=\"20\" height=\"20\" alt=\"\">");
        assert!(scene_text_nodes(&render_scene(&empty, &sheet, 80, 30)).is_empty());
    }

    #[test]
    fn relative_position_offsets_a_block_without_moving_following_content() {
        let document = parse("<div class=\"a\"></div><div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".a { position: relative; top: 4px; left: 20px; width: 10px; height: 4px; background: #ff0000; } \
             .b { margin-top: 6px; height: 4px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(20, 4), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(19, 4), Color::WHITE);
        assert_eq!(frame.pixel(0, 4), Color::WHITE);
        assert_eq!(frame.pixel(20, 8), Color::WHITE);
        // Following content keeps its normal-flow position.
        assert_eq!(frame.pixel(0, 10), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(20, 10), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn absolute_position_places_boxes_out_of_flow() {
        let document = parse(
            "<div class=\"host\"><div class=\"abs\"></div><div class=\"sib\"></div><div class=\"abs2\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".host { position: relative; width: 40px; height: 20px; } \
             .sib { height: 4px; background: #00ff00; } \
             .abs { position: absolute; top: 5px; left: 10px; width: 8px; height: 6px; background: #ff0000; } \
             .abs2 { position: absolute; right: 5px; bottom: 2px; width: 6px; height: 4px; background: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 60, 30);
        assert_eq!(frame.pixel(10, 5), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(17, 10), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(9, 5), Color::WHITE);
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(29, 14), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(34, 17), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(28, 14), Color::WHITE);
        assert_eq!(frame.pixel(10, 20), Color::WHITE);
    }

    #[test]
    fn border_box_width_includes_padding_and_border() {
        let document = parse("<div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".b { box-sizing: border-box; width: 20px; padding: 3px; border: 2px solid #000000; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        // Total border box is 20 wide: 2 border + 3 padding each side, 10 content.
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 0, 0, 255));
        assert_eq!(frame.pixel(19, 0), Color::rgba(0, 0, 0, 255));
        assert_eq!(frame.pixel(20, 0), Color::WHITE);
        assert_eq!(frame.pixel(5, 5), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(14, 5), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn border_box_height_includes_padding_and_border() {
        let document = parse("<div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".b { box-sizing: border-box; width: 20px; height: 20px; padding: 3px; border: 2px solid #000000; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        // Total border box is 20 tall: 2 border + 3 padding each side, 10 content.
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 0, 0, 255));
        assert_eq!(frame.pixel(0, 19), Color::rgba(0, 0, 0, 255));
        assert_eq!(frame.pixel(0, 20), Color::WHITE);
        assert_eq!(frame.pixel(10, 5), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(10, 14), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(10, 18), Color::rgba(0, 0, 0, 255));
    }

    #[test]
    fn absolute_border_box_width_uses_the_containing_width() {
        let document = parse("<div class=\"p\"><div class=\"b\"></div></div>");
        let sheet = StyleSheet::parse(
            ".p { position: relative; width: 40px; height: 20px; background: #0000ff; } \
             .b { position: absolute; width: 100%; height: 10px; box-sizing: border-box; border: 2px solid #000000; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 50, 30);
        // 100% of the 40px parent is the border box, not the content box.
        assert_eq!(frame.pixel(0, 5), Color::rgba(0, 0, 0, 255));
        assert_eq!(frame.pixel(2, 5), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(37, 5), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(38, 5), Color::rgba(0, 0, 0, 255));
        assert_eq!(frame.pixel(39, 5), Color::rgba(0, 0, 0, 255));
    }

    #[test]
    fn min_and_max_height_clamp_the_box() {
        let document = parse("<div class=\"a\"></div><div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".a { height: 4px; min-height: 12px; background: #ff0000; } \
             .b { height: 20px; max-height: 8px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(0, 11), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 12), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 19), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 20), Color::WHITE);
    }

    #[test]
    fn adjacent_block_margins_collapse_to_the_larger() {
        let document = parse("<div class=\"a\"></div><div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".a { height: 4px; margin-bottom: 6px; background: #ff0000; } \
             .b { height: 4px; margin-top: 10px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 20, 30);
        assert_eq!(frame.pixel(1, 3), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(1, 13), Color::WHITE);
        assert_eq!(frame.pixel(1, 14), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(1, 20), Color::WHITE);
    }

    #[test]
    fn ua_typography_renders_heading_hr_and_list_indent() {
        let sheet = StyleSheet::default();
        let document = parse("<h1>Hi</h1>");
        let scene = render_scene(&document, &sheet, 60, 40);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts[0].3, 2);
        assert_eq!(texts[0].0.y, 7);
        let document = parse("<hr>");
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(frame.pixel(1, 4), Color::BLACK);
        let document = parse("<ul><li><div class=\"b\"></div></li></ul>");
        let sheet = StyleSheet::parse(".b { width: 8px; height: 4px; background: #ff0000; }");
        let frame = render_frame(&document, &sheet, 20, 10);
        assert_eq!(frame.pixel(14, 1), Color::rgba(255, 0, 0, 255));
        assert_ne!(frame.pixel(1, 1), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn vertical_align_positions_inline_blocks_on_the_line() {
        let document = parse(
            "<div class=\"line\"><span class=\"tall\"></span><span class=\"short\"></span></div>",
        );
        let sheet = StyleSheet::parse(
            ".tall { display: inline-block; width: 6px; height: 20px; background: #ff0000; } \
             .short { display: inline-block; width: 6px; height: 8px; background: #00ff00; vertical-align: bottom; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(7, 12), Color::rgba(0, 255, 0, 255));
        assert_ne!(frame.pixel(7, 11), Color::rgba(0, 255, 0, 255));
        let sheet = StyleSheet::parse(
            ".tall { display: inline-block; width: 6px; height: 20px; background: #ff0000; } \
             .short { display: inline-block; width: 6px; height: 8px; background: #00ff00; vertical-align: middle; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(7, 6), Color::rgba(0, 255, 0, 255));
        assert_ne!(frame.pixel(7, 5), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn text_indent_shifts_the_first_line_only() {
        let document = parse("<p class=\"i\">one two three</p>");
        let sheet = StyleSheet::parse(".i { width: 30px; text-indent: 10px; }");
        let scene = render_scene(&document, &sheet, 40, 20);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts[0].0.x, 10);
        assert!(texts
            .iter()
            .any(|(rect, _, _, _)| rect.x == 0 && rect.y > texts[0].0.y));
    }

    #[test]
    fn white_space_nowrap_keeps_text_on_one_line() {
        let document = parse("<p class=\"n\">one two three</p>");
        let sheet = StyleSheet::parse(".n { white-space: nowrap; }");
        let scene = render_scene(&document, &sheet, 30, 20);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 3);
        let first_y = texts[0].0.y;
        assert!(texts.iter().all(|(rect, _, _, _)| rect.y == first_y));
        let sheet = StyleSheet::parse(".n { white-space: normal; }");
        let scene = render_scene(&document, &sheet, 30, 20);
        let texts = scene_text_nodes(&scene);
        let first_y = texts[0].0.y;
        assert!(texts.iter().any(|(rect, _, _, _)| rect.y != first_y));
    }

    #[test]
    fn white_space_pre_preserves_spaces_and_newlines() {
        let document = parse("<pre class=\"p\">  a   b\nc</pre>");
        let sheet = StyleSheet::parse(".p { white-space: pre; }");
        let scene = render_scene(&document, &sheet, 80, 40);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts[0].1, "  a   ");
        assert_eq!(texts[1].1, "b");
        assert_eq!(
            texts[1].0.x,
            text::engine().width("  a   ", 1),
            "preserved spaces keep their advance"
        );
        assert_eq!(texts[2].1, "c");
        assert!(texts[2].0.y > texts[0].0.y);
    }

    #[test]
    fn white_space_pre_wrap_wraps_while_preserving_spaces() {
        let document = parse("<p class=\"p\">aa   bb   cc</p>");
        let sheet = StyleSheet::parse(".p { white-space: pre-wrap; width: 30px; }");
        let scene = render_scene(&document, &sheet, 60, 40);
        let texts = scene_text_nodes(&scene);
        assert!(texts.len() >= 2);
        assert!(texts.iter().any(|(_, text, _, _)| text.contains("aa   ")));
        let first_y = texts[0].0.y;
        assert!(texts.iter().any(|(rect, _, _, _)| rect.y > first_y));
    }

    #[test]
    fn white_space_pre_line_keeps_newlines_but_collapses_spaces() {
        let document = parse("<p class=\"p\">a   b\nc</p>");
        let sheet = StyleSheet::parse(".p { white-space: pre-line; }");
        let scene = render_scene(&document, &sheet, 80, 40);
        let texts = scene_text_nodes(&scene);
        assert!(texts.iter().all(|(_, text, _, _)| !text.contains("   ")));
        let first_y = texts[0].0.y;
        assert!(texts.iter().any(|(rect, _, _, _)| rect.y > first_y));
    }

    #[test]
    fn text_decoration_paints_underline_line_through_and_overline() {
        let document = parse("<div class=\"u\"><span>O</span></div>");
        let sheet = StyleSheet::parse(".u { text-decoration: underline; }");
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(frame.pixel(2, 7), Color::BLACK);
        let sheet = StyleSheet::parse(".u { text-decoration: line-through; }");
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(frame.pixel(1, 3), Color::BLACK);
        let sheet = StyleSheet::parse(".u { text-decoration: overline; }");
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(frame.pixel(0, 0), Color::BLACK);
    }

    #[test]
    fn text_decoration_color_and_styles_paint() {
        let document = parse("<div class=\"u\">OOOO</div>");
        let sheet = StyleSheet::parse(
            ".u { text-decoration: underline dotted; text-decoration-color: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 30, 20);
        assert_eq!(frame.pixel(0, 7), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(1, 7), Color::WHITE);
        assert_eq!(frame.pixel(3, 7), Color::rgba(0, 255, 0, 255));

        let sheet = StyleSheet::parse(
            ".u { text-decoration: underline dashed; text-decoration-color: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 30, 20);
        assert_eq!(frame.pixel(0, 7), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(2, 7), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(3, 7), Color::WHITE);
        assert_eq!(frame.pixel(5, 7), Color::rgba(0, 0, 255, 255));

        let sheet = StyleSheet::parse(".u { text-decoration: underline double; }");
        let frame = render_frame(&document, &sheet, 30, 20);
        assert_eq!(frame.pixel(0, 7), Color::BLACK);
        assert_eq!(frame.pixel(0, 8), Color::WHITE);
        assert_eq!(frame.pixel(0, 9), Color::BLACK);
    }

    #[test]
    fn border_style_draws_dashed_and_dotted_borders() {
        let document = parse("<div class=\"box\"></div>");
        let sheet = StyleSheet::parse(
            ".box { width: 8px; height: 4px; border-top: 2px dashed #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 10, 6);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(1, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(2, 0), Color::WHITE);
        assert_eq!(frame.pixel(4, 0), Color::rgba(255, 0, 0, 255));
        let sheet = StyleSheet::parse(
            ".box { width: 8px; height: 4px; border-top: 1px dotted #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 10, 6);
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(1, 0), Color::WHITE);
        assert_eq!(frame.pixel(2, 0), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(3, 0), Color::WHITE);
    }

    #[test]
    fn border_radius_rounds_background_and_border() {
        let document = parse("<div class=\"box\"></div>");
        let sheet = StyleSheet::parse(
            ".box { width: 10px; height: 10px; background: #ff0000; border-radius: 4px; }",
        );
        let frame = render_frame(&document, &sheet, 12, 12);
        assert_eq!(frame.pixel(5, 5), Color::rgba(255, 0, 0, 255));
        assert_ne!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        let sheet = StyleSheet::parse(
            ".box { width: 12px; height: 12px; border: 2px solid #0000ff; background: #ff0000; border-radius: 4px; }",
        );
        let frame = render_frame(&document, &sheet, 14, 14);
        assert_eq!(frame.pixel(6, 6), Color::rgba(255, 0, 0, 255));
        assert_ne!(frame.pixel(0, 0), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(6, 1), Color::rgba(0, 0, 255, 255));
    }

    #[test]
    fn overflow_hidden_clips_children_to_the_box() {
        let document = parse("<div class=\"frame\"><div class=\"big\"></div></div>");
        let sheet = StyleSheet::parse(
            ".frame { width: 10px; height: 8px; overflow: hidden; background: #ffffff; } \
             .big { width: 30px; height: 30px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(2, 2), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 20), Color::WHITE);
        let sheet = StyleSheet::parse(
            ".frame { width: 10px; height: 8px; overflow: visible; } \
             .big { width: 30px; height: 30px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(20, 20), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn text_transform_changes_painted_text_and_inherits() {
        let document = parse(
            "<p class=\"u\">hello <span>world</span></p><p class=\"l\">HELLO</p><p class=\"c\">hello there</p>",
        );
        let sheet = StyleSheet::parse(
            ".u { text-transform: uppercase } .l { text-transform: lowercase } .c { text-transform: capitalize }",
        );
        let scene = render_scene(&document, &sheet, 100, 60);
        let texts: Vec<String> = scene_text_nodes(&scene)
            .into_iter()
            .map(|(_, text, ..)| text)
            .collect();
        assert!(texts.iter().any(|text| text == "HELLO"), "{texts:?}");
        assert!(texts.iter().any(|text| text == "WORLD"), "{texts:?}");
        assert!(texts.iter().any(|text| text == "hello"), "{texts:?}");
        assert!(texts.iter().any(|text| text == "Hello"), "{texts:?}");
        assert!(texts.iter().any(|text| text == "There"), "{texts:?}");
    }

    #[test]
    fn form_controls_paint_boxes_labels_and_check_marks() {
        let sheet = StyleSheet::parse("");
        let checked_doc = parse("<input type=\"checkbox\" checked>");
        let unchecked_doc = parse("<input type=\"checkbox\">");
        let checked_frame = render_frame(&checked_doc, &sheet, 20, 20);
        let unchecked_frame = render_frame(&unchecked_doc, &sheet, 20, 20);
        assert_eq!(checked_frame.pixel(4, 4), Color::BLACK, "check mark");
        assert_eq!(unchecked_frame.pixel(4, 4), Color::WHITE, "empty box");
        assert_eq!(
            unchecked_frame.pixel(0, 0),
            Color::rgba(90, 90, 90, 255),
            "control border"
        );
        assert_eq!(unchecked_frame.pixel(15, 15), Color::WHITE, "outside the box");

        let input_doc = parse("<input value=\"Ann\">");
        let scene = render_scene(&input_doc, &sheet, 120, 20);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Ann");
        let frame = render_frame(&input_doc, &sheet, 120, 20);
        assert_eq!(frame.pixel(0, 0), Color::rgba(90, 90, 90, 255));
        assert_eq!(frame.pixel(2, 2), Color::WHITE);

        let select_doc = parse(
            "<select><option value=\"a\">Alpha</option><option value=\"b\" selected>Beta</option></select>",
        );
        let scene = render_scene(&select_doc, &sheet, 120, 24);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Beta");

        let button_doc = parse("<button>Go</button>");
        let scene = render_scene(&button_doc, &sheet, 60, 20);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Go");
        let frame = render_frame(&button_doc, &sheet, 60, 20);
        assert_eq!(frame.pixel(0, 0), Color::rgba(90, 90, 90, 255));
        assert_eq!(frame.pixel(2, 2), Color::rgba(220, 220, 220, 255));

        let hidden_doc = parse("<input type=\"hidden\" value=\"secret\">");
        let scene = render_scene(&hidden_doc, &sheet, 40, 20);
        assert!(scene_text_nodes(&scene).is_empty());
    }

    #[test]
    fn form_controls_paint_placeholders_in_a_muted_colour() {
        let sheet = StyleSheet::parse("");
        let muted = Color::rgba(117, 117, 117, 255);
        let placeholder_doc = parse("<input placeholder=\"Your name\">");
        let scene = render_scene(&placeholder_doc, &sheet, 140, 20);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Your name");
        assert_eq!(texts[0].2, muted, "placeholder text is muted");
        let frame = render_frame(&placeholder_doc, &sheet, 140, 20);
        assert_eq!(frame.pixel(2, 2), Color::WHITE, "placeholder leaves the box white");

        let filled_doc = parse("<input placeholder=\"Your name\" value=\"Ann\">");
        let scene = render_scene(&filled_doc, &sheet, 140, 20);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Ann");
        assert_eq!(texts[0].2, Color::BLACK, "a value paints in the control colour");

        let textarea_doc = parse("<textarea placeholder=\"Note\"></textarea>");
        let scene = render_scene(&textarea_doc, &sheet, 180, 40);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Note");
        assert_eq!(texts[0].2, muted);

        let filled_textarea = parse("<textarea placeholder=\"Note\">hello</textarea>");
        let scene = render_scene(&filled_textarea, &sheet, 180, 40);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "hello");
        assert_eq!(texts[0].2, Color::BLACK);

        let checkbox_doc = parse("<input type=\"checkbox\" placeholder=\"ignored\">");
        let scene = render_scene(&checkbox_doc, &sheet, 20, 20);
        assert!(scene_text_nodes(&scene).is_empty(), "checkbox paints no placeholder");
    }

    #[test]
    fn focused_control_paints_focus_ring_and_caret_from_live_dom() {
        use crate::dom::Dom;
        let mut dom = Dom::parse("<input id=\"f\">");
        let f = dom.get_element_by_id("f").unwrap();
        assert!(dom.focus(f));
        let document = dom.to_document();
        let sheet = StyleSheet::parse("input { margin: 4px; }");
        let frame = render_frame(&document, &sheet, 160, 24);
        let ring = Color::rgba(26, 115, 232, 255);
        assert_eq!(frame.pixel(2, 2), ring, "focus ring wraps the border box");
        // content starts at margin 4 + border 1 + padding 2 = 7
        assert_eq!(frame.pixel(7, 7), Color::BLACK, "caret at the start of an empty field");
        let scene = render_scene(&document, &sheet, 160, 24);
        assert!(scene_text_nodes(&scene).is_empty());

        let mut dom = Dom::parse("<div id=\"box\"><input id=\"f\"></div>");
        let f = dom.get_element_by_id("f").unwrap();
        assert!(dom.focus(f));
        let document = dom.to_document();
        let sheet = StyleSheet::parse(
            "div { width: 200px; height: 40px; }\
             div:focus-within { background: #00ff00; }\
             input:focus-visible { background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 220, 60);
        assert_eq!(frame.pixel(150, 5), Color::rgba(0, 255, 0, 255), "focus-within on the ancestor");
        assert_eq!(frame.pixel(2, 2), Color::rgba(255, 0, 0, 255), "author :focus-visible rule wins over the UA box");
    }

    #[test]
    fn cascade_matches_sibling_combinators_and_pseudo_classes() {
        let document = parse("<div class=\"row\"><p>One</p><p>Two</p></div>");
        let sheet = StyleSheet::parse(
            ".row p:first-child { background: #ff0000; height: 8px; }\n\
             .row p + p { background: #00ff00; height: 8px; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(30, 2), Color::rgba(255, 0, 0, 255), "first p red");
        assert_eq!(frame.pixel(30, 10), Color::rgba(0, 255, 0, 255), "second p green");
    }

    #[test]
    fn range_color_progress_meter_and_textarea_paint() {
        let sheet = StyleSheet::parse("");
        let range_doc = parse("<input type=\"range\" min=\"0\" max=\"100\" value=\"50\">");
        let frame = render_frame(&range_doc, &sheet, 140, 24);
        assert_eq!(frame.pixel(10, 5), Color::rgba(180, 180, 180, 255), "range track");
        assert_eq!(frame.pixel(60, 5), Color::BLACK, "range thumb at the midpoint");
        assert_ne!(frame.pixel(115, 5), Color::BLACK, "thumb does not reach the end");

        let color_doc = parse("<input type=\"color\" value=\"#ff0000\">");
        let frame = render_frame(&color_doc, &sheet, 40, 40);
        assert_eq!(frame.pixel(10, 10), Color::rgba(255, 0, 0, 255), "colour swatch");

        let progress_doc = parse("<progress max=\"10\" value=\"5\"></progress>");
        let frame = render_frame(&progress_doc, &sheet, 140, 24);
        assert_eq!(frame.pixel(10, 5), Color::rgba(60, 120, 220, 255), "progress fill");
        assert_eq!(frame.pixel(100, 5), Color::rgba(230, 230, 230, 255), "progress track");

        let meter_doc = parse("<meter min=\"0\" max=\"10\" value=\"5\"></meter>");
        let frame = render_frame(&meter_doc, &sheet, 140, 24);
        assert_eq!(frame.pixel(10, 5), Color::rgba(60, 160, 80, 255), "meter fill");
        assert_eq!(frame.pixel(100, 5), Color::rgba(230, 230, 230, 255), "meter track");

        let textarea_doc = parse("<textarea>one\ntwo</textarea>");
        let scene = render_scene(&textarea_doc, &sheet, 200, 60);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 2, "textarea keeps both lines");
        assert_eq!(texts[0].1, "one");
        assert_eq!(texts[1].1, "two");
        assert!(texts[1].0.y > texts[0].0.y, "second line sits below the first");
    }

    #[test]
    fn radio_check_marks_and_multiple_select_paint() {
        let sheet = StyleSheet::parse("");
        let radio_doc = parse("<input type=\"radio\" checked>");
        let frame = render_frame(&radio_doc, &sheet, 20, 20);
        assert_eq!(frame.pixel(3, 3), Color::WHITE, "radio dot is inset");
        assert_eq!(frame.pixel(5, 5), Color::BLACK, "radio dot");

        let multiple_doc = parse(
            "<select multiple><option value=\"a\" selected>Alpha</option><option value=\"b\">Beta</option><option value=\"c\" selected>Gamma</option></select>",
        );
        let scene = render_scene(&multiple_doc, &sheet, 160, 24);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Alpha, Gamma");
    }

    #[test]
    fn cascade_matches_validity_pseudo_classes() {
        let document = parse("<input required><input required value=\"ok\">");
        let sheet = StyleSheet::parse(
            "input { width: 40px; height: 8px; }\n\
             input:invalid { background: #ff0000; }\n\
             input:valid { background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 120, 20);
        assert_eq!(
            frame.pixel(20, 12),
            Color::rgba(255, 0, 0, 255),
            "empty required input is invalid"
        );
        assert_eq!(
            frame.pixel(60, 12),
            Color::rgba(0, 255, 0, 255),
            "filled required input is valid"
        );
    }

    #[test]
    fn file_input_paints_names_or_choose_file() {
        let sheet = StyleSheet::parse("");
        let doc = parse("<input type=\"file\">");
        let scene = render_scene(&doc, &sheet, 220, 24);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Choose File");

        let doc = parse("<input type=\"file\" value=\"report.pdf\">");
        let scene = render_scene(&doc, &sheet, 220, 24);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "report.pdf");
    }

    #[test]
    fn grid_columns_place_items_and_fr_tracks_split_space() {
        let document = parse(
            "<div class=\"grid\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 1fr 2fr; column-gap: 5px; } \
             .a { height: 8px; background: #ff0000; } \
             .b { height: 8px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 50, 30);
        // 50px grid - 5px gap = 45px: 1fr = 15px, 2fr = 30px.
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(14, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(15, 0), Color::WHITE, "column gap");
        assert_eq!(frame.pixel(20, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(49, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(document_height(&document, &sheet, 50), 8);
    }

    #[test]
    fn grid_wraps_items_into_rows_with_row_gap_and_template_rows() {
        let document = parse(
            "<div class=\"grid\"><div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 10px 10px; \
             grid-template-rows: 12px; row-gap: 3px; } \
             .a { height: 8px; background: #ff0000; } \
             .b { height: 8px; background: #00ff00; } \
             .c { height: 8px; background: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(10, 0), Color::rgba(0, 255, 0, 255));
        // The first row is 12px tall, then a 3px gap before the second row.
        assert_eq!(frame.pixel(0, 11), Color::WHITE);
        assert_eq!(frame.pixel(0, 15), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(0, 23), Color::WHITE);
        assert_eq!(document_height(&document, &sheet, 40), 12 + 3 + 8);
    }

    #[test]
    fn grid_auto_columns_size_to_their_content() {
        let document = parse(
            "<div class=\"grid\"><div class=\"a\"></div><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: auto auto; } \
             .a { width: 10px; height: 8px; background: #ff0000; } \
             .b { width: 20px; height: 8px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 60, 30);
        assert_eq!(frame.pixel(9, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(10, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(29, 0), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(30, 0), Color::WHITE);
    }

    #[test]
    fn grid_stretch_and_center_align_items_within_their_row() {
        let document = parse(
            "<div class=\"s\"><div class=\"a\"></div></div>\
             <div class=\"c\"><div class=\"b\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".s { display: grid; grid-template-columns: 20px; grid-template-rows: 20px; } \
             .c { display: grid; grid-template-columns: 20px; grid-template-rows: 20px; \
             align-items: center; } \
             .a { background: #ff0000; } \
             .b { height: 8px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 40, 60);
        // The stretched grid item fills its 20px row.
        assert_eq!(frame.pixel(0, 19), Color::rgba(255, 0, 0, 255));
        // The centred item starts at (20 - 8) / 2 = 6px inside the second row.
        assert_eq!(frame.pixel(0, 20), Color::WHITE);
        assert_eq!(frame.pixel(0, 26), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 33), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 34), Color::WHITE);
    }

    #[test]
    fn grid_justify_content_offsets_fixed_tracks_and_text_becomes_an_item() {
        let document = parse("<div class=\"grid\">Hi<div class=\"a\"></div></div>");
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 10px 10px; \
             justify-content: center; column-gap: 4px; } \
             .a { height: 8px; background: #ff0000; }",
        );
        // 40px wide: 10 + 4 + 10 = 24px of tracks, 16px left over, centred at 8px.
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(frame.pixel(7, 0), Color::WHITE);
        assert_eq!(frame.pixel(21, 0), Color::WHITE);
        assert_eq!(frame.pixel(22, 0), Color::rgba(255, 0, 0, 255));
        let scene = render_scene(&document, &sheet, 40, 30);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Hi");
        assert_eq!(texts[0].0.x, 8);
    }

    #[test]
    fn grid_item_spans_and_explicit_placement() {
        let document = parse(
            "<div class=\"grid\">\
               <div class=\"wide\"></div>\
               <div class=\"a\"></div>\
               <div class=\"b\"></div>\
               <div class=\"at\"></div>\
             </div>",
        );
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 10px 10px 10px; } \
             .wide { grid-column: 1 / 3; height: 8px; background: #ff0000; } \
             .a { height: 8px; background: #00ff00; } \
             .b { height: 8px; background: #0000ff; } \
             .at { grid-column: 2; grid-row: 2; height: 8px; background: #ffff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 30);
        // The wide item spans columns 1-2 and auto-placement fills column 3.
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(19, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(20, 0), Color::rgba(0, 255, 0, 255));
        // The next auto item wraps to row 2, and the explicit item sits at 2/2.
        assert_eq!(frame.pixel(0, 8), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(10, 8), Color::rgba(255, 255, 0, 255));
        assert_eq!(frame.pixel(20, 8), Color::WHITE);
        assert_eq!(document_height(&document, &sheet, 40), 16);
    }

    #[test]
    fn grid_auto_span_and_row_span_expand_tracks() {
        let document = parse(
            "<div class=\"grid\">\
               <div class=\"wide\"></div>\
               <div class=\"tall\"></div>\
             </div>",
        );
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 10px 10px; \
             grid-template-rows: 10px 10px; row-gap: 2px; } \
             .wide { grid-column: span 2; height: 10px; background: #ff0000; } \
             .tall { grid-row: span 2; height: 30px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 40, 60);
        // The wide item fills both columns of row 1.
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(19, 0), Color::rgba(255, 0, 0, 255));
        // The tall item starts on row 2 and its span expands the implicit row
        // so its 30px height fits (10px row + 2px gap + 18px implicit row).
        assert_eq!(frame.pixel(0, 12), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 41), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 42), Color::WHITE);
        assert_eq!(document_height(&document, &sheet, 40), 42);
    }

    #[test]
    fn flex_order_and_align_self_override_container_alignment() {
        let document = parse(
            "<div class=\"row\"><div class=\"first\"></div><div class=\"second\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".row { display: flex; align-items: flex-start; height: 20px; } \
             .first { order: 2; width: 10px; height: 8px; background: #ff0000; } \
             .second { order: 1; width: 10px; height: 8px; background: #00ff00; \
             align-self: flex-end; }",
        );
        let frame = render_frame(&document, &sheet, 30, 20);
        // .second sorts first and its align-self puts it at the container bottom.
        assert_eq!(frame.pixel(0, 12), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 0), Color::WHITE);
        // .first sorts second and keeps the container's flex-start alignment.
        assert_eq!(frame.pixel(10, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(10, 12), Color::WHITE);
    }

    #[test]
    fn grid_order_and_align_self_override_container_alignment() {
        let document = parse(
            "<div class=\"grid\"><div class=\"first\"></div><div class=\"second\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 10px 10px; \
             grid-template-rows: 20px; align-items: start; } \
             .first { order: 2; height: 8px; background: #ff0000; } \
             .second { order: 1; height: 8px; background: #00ff00; align-self: end; }",
        );
        let frame = render_frame(&document, &sheet, 30, 30);
        // .second sorts first into column 1 and aligns to the 20px row's bottom.
        assert_eq!(frame.pixel(0, 12), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(0, 0), Color::WHITE);
        // .first sorts second into column 2 with the container's start alignment.
        assert_eq!(frame.pixel(10, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(10, 12), Color::WHITE);
    }

    #[test]
    fn text_align_justify_spreads_words_on_wrapped_lines() {
        let document = parse("<p class=\"j\">aa bb cc dd</p>");
        let sheet = StyleSheet::parse(".j { width: 40px; text-align: justify; }");
        let scene = render_scene(&document, &sheet, 60, 80);
        let texts = scene_text_nodes(&scene);
        let rect_of = |word: &str| {
            texts
                .iter()
                .find(|(_, text, _, _)| text == word)
                .map(|(rect, _, _, _)| *rect)
                .unwrap_or_else(|| panic!("missing word {word}"))
        };
        // "aa bb" fills the 40px line: the extra 13px goes into its one space.
        let bb = rect_of("bb");
        assert_eq!(bb.x, 29);
        assert_eq!(bb.x + bb.width, 40);
        // The last line ("cc dd") is not justified.
        let dd = rect_of("dd");
        assert_eq!(dd.x, 16);
        assert!(dd.y > 0);
    }

    #[test]
    fn word_break_break_all_wraps_inside_words() {
        let document = parse("<p class=\"b\">abcdefgh</p>");
        let sheet = StyleSheet::parse(".b { width: 20px; word-break: break-all; }");
        let scene = render_scene(&document, &sheet, 40, 80);
        let texts = scene_text_nodes(&scene);
        assert!(texts.len() > 1, "the word is split across lines");
        for (rect, _, _, _) in &texts {
            assert!(rect.width <= 20, "every piece fits the line");
        }
    }

    #[test]
    fn overflow_wrap_break_word_breaks_only_overlong_words() {
        let document = parse(
            "<p class=\"n\">supercalifragilistic</p><p class=\"w\">supercalifragilistic</p>",
        );
        let sheet = StyleSheet::parse(
            ".n { width: 40px; } .w { width: 40px; overflow-wrap: break-word; }",
        );
        let scene = render_scene(&document, &sheet, 60, 120);
        let texts = scene_text_nodes(&scene);
        let normal: Vec<_> = texts.iter().filter(|(rect, _, _, _)| rect.y == 0).collect();
        let wrapped: Vec<_> = texts.iter().filter(|(rect, _, _, _)| rect.y > 0).collect();
        // Without break-word the overlong word overflows as one node.
        assert_eq!(normal.len(), 1);
        assert!(normal[0].0.width > 40);
        // break-word splits it across lines, each inside the 40px box.
        assert!(wrapped.len() > 1);
        for (rect, _, _, _) in wrapped {
            assert!(rect.width <= 40);
        }
    }

    #[test]
    fn visibility_hidden_keeps_layout_space_but_paints_nothing() {
        let document = parse(
            "<div class=\"wrap\"><div class=\"h\">Hi</div><div class=\"v\">Yo</div></div>",
        );
        let sheet = StyleSheet::parse(
            ".h { visibility: hidden; height: 10px; background: #ff0000; } \
             .v { height: 10px; background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 30, 30);
        // The hidden box paints no background and no text, but keeps its height.
        assert_eq!(frame.pixel(0, 0), Color::WHITE);
        assert_eq!(frame.pixel(0, 5), Color::WHITE);
        assert_eq!(frame.pixel(0, 10), Color::rgba(0, 255, 0, 255));
        assert_eq!(document_height(&document, &sheet, 30), 20);
        let scene = render_scene(&document, &sheet, 30, 30);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Yo");
    }

    #[test]
    fn visibility_hidden_child_can_override_to_visible() {
        let document = parse(
            "<div class=\"h\"><span class=\"v\">Shown</span> <span class=\"x\">Gone</span></div>",
        );
        let sheet = StyleSheet::parse(
            ".h { visibility: hidden; background: #ff0000; } \
             .v { visibility: visible; } ",
        );
        let frame = render_frame(&document, &sheet, 80, 20);
        // The hidden parent's background is not painted.
        assert_eq!(frame.pixel(70, 0), Color::WHITE);
        let scene = render_scene(&document, &sheet, 80, 20);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts.len(), 1);
        assert_eq!(texts[0].1, "Shown");
    }

    #[test]
    fn media_queries_change_painted_text_with_viewport() {
        let document = parse(
            "<style>p { color: #ff0000; } @media (min-width: 100px) { p { color: #0000ff; } }</style><p>Hi</p>",
        );
        let sheet = StyleSheet::parse(&document_text(&document));
        let wide = render_scene(&document, &sheet, 160, 30);
        assert_eq!(
            scene_text_nodes(&wide)[0].2,
            Color::rgba(0, 0, 255, 255)
        );
        let narrow = render_scene(&document, &sheet, 80, 30);
        assert_eq!(
            scene_text_nodes(&narrow)[0].2,
            Color::rgba(255, 0, 0, 255)
        );
    }

    #[test]
    fn line_height_advances_wrapped_lines() {
        let document = parse("<p class=\"h\">one two three</p>");
        let sheet = StyleSheet::parse(".h { width: 30px; line-height: 20px; }");
        let scene = render_scene(&document, &sheet, 40, 60);
        let texts = scene_text_nodes(&scene);
        assert!(texts.iter().any(|(rect, _, _, _)| rect.y == 20));
        let sheet = StyleSheet::parse(".h { width: 30px; line-height: 1.5; }");
        let scene = render_scene(&document, &sheet, 40, 60);
        let texts = scene_text_nodes(&scene);
        assert!(texts.iter().any(|(rect, _, _, _)| rect.y == 11));
    }

    #[test]
    fn list_items_paint_bullet_and_decimal_markers() {
        let document = parse("<ul><li>One</li></ul>");
        let sheet = StyleSheet::default();
        let scene = render_scene(&document, &sheet, 60, 30);
        let texts = scene_text_nodes(&scene);
        assert!(texts.iter().any(|(_, text, _, _)| text == "\u{2022}"));
        assert!(texts.iter().any(|(_, text, _, _)| text == "One"));
        let document = parse("<ol><li>a</li><li>b</li></ol>");
        let scene = render_scene(&document, &sheet, 60, 40);
        let texts = scene_text_nodes(&scene);
        assert!(texts.iter().any(|(_, text, _, _)| text == "1."));
        assert!(texts.iter().any(|(_, text, _, _)| text == "2."));
        let sheet = StyleSheet::parse("ul { list-style: none; }");
        let document = parse("<ul><li>One</li></ul>");
        let scene = render_scene(&document, &sheet, 60, 30);
        let texts = scene_text_nodes(&scene);
        assert!(!texts.iter().any(|(_, text, _, _)| text == "\u{2022}"));
        let sheet = StyleSheet::parse("ol { list-style-type: disc; padding-left: 14px; }");
        let document = parse("<ol><li>a</li></ol>");
        let scene = render_scene(&document, &sheet, 60, 30);
        let texts = scene_text_nodes(&scene);
        assert!(texts.iter().any(|(_, text, _, _)| text == "\u{2022}"));
    }

    #[test]
    fn overflow_auto_paints_a_vertical_scrollbar_when_content_overflows() {
        let document = parse("<div class=\"sc\"><div class=\"big\"></div></div>");
        let sheet = StyleSheet::parse(
            ".sc { width: 20px; height: 10px; overflow: auto; } \
             .big { width: 10px; height: 30px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 24, 16);
        assert_eq!(frame.pixel(2, 2), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(2, 12), Color::WHITE, "content clipped to the box");
        assert_eq!(frame.pixel(17, 0), Color::rgba(128, 128, 128, 255), "thumb at the top");
        assert_eq!(frame.pixel(17, 8), Color::rgba(192, 192, 192, 255), "track below the thumb");
        let sheet = StyleSheet::parse(
            ".sc { width: 20px; height: 10px; overflow: hidden; } \
             .big { width: 10px; height: 30px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 24, 16);
        assert_eq!(frame.pixel(17, 2), Color::WHITE, "hidden draws no scrollbar");
        let document = parse("<div class=\"sc\"></div>");
        let sheet = StyleSheet::parse(".sc { width: 20px; height: 10px; overflow: scroll; }");
        let frame = render_frame(&document, &sheet, 24, 16);
        assert_ne!(frame.pixel(17, 2), Color::WHITE, "scroll always shows a bar");
    }

    #[test]
    fn scrollbar_width_none_hides_the_painted_scrollbar() {
        let html = "<div class=\"sc\"><div class=\"big\"></div></div>";
        let sheet = StyleSheet::parse(
            ".sc { width: 20px; height: 10px; overflow: auto; } \
             .big { width: 10px; height: 30px; background: #ff0000; }",
        );
        let frame = render_frame(&parse(html), &sheet, 24, 16);
        assert_eq!(
            frame.pixel(17, 0),
            Color::rgba(128, 128, 128, 255),
            "overflowing auto box paints an engine scrollbar before hiding"
        );

        let sheet = StyleSheet::parse(
            ".sc { width: 20px; height: 10px; overflow: auto; scrollbar-width: none; } \
             .big { width: 10px; height: 30px; background: #ff0000; }",
        );
        let frame = render_frame(&parse(html), &sheet, 24, 16);
        assert_eq!(
            frame.pixel(17, 2),
            Color::WHITE,
            "scrollbar-width:none suppresses the engine scrollbar the page hid"
        );
    }

    #[test]
    fn percentage_border_radius_rounds_a_square_dot() {
        let html = "<div class=\"dot\"></div>";
        // `border-radius: 50%` on a square red dot paints a circle: the corner
        // is clipped instead of staying a square block.
        let sheet = StyleSheet::parse(
            ".dot { width: 12px; height: 12px; background: #ff0000; border-radius: 50%; }",
        );
        let frame = render_frame(&parse(html), &sheet, 14, 14);
        assert_ne!(
            frame.pixel(0, 0),
            Color::rgba(255, 0, 0, 255),
            "50% radius rounds the corner instead of painting a square"
        );
        assert_eq!(
            frame.pixel(6, 6),
            Color::rgba(255, 0, 0, 255),
            "the dot's centre stays painted"
        );

        // Pixel radii still resolve through the same storage.
        let sheet = StyleSheet::parse(
            ".dot { width: 12px; height: 12px; background: #ff0000; border-radius: 6px; }",
        );
        let frame = render_frame(&parse(html), &sheet, 14, 14);
        assert_ne!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn opacity_blends_the_block_and_its_children() {
        let document = parse("<div class=\"o\"><div class=\"c\"></div></div>");
        let sheet = StyleSheet::parse(
            ".o { opacity: 0.5; } .c { width: 6px; height: 4px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 10, 8);
        assert_eq!(frame.pixel(1, 1), Color::rgba(255, 128, 128, 255));
        let sheet = StyleSheet::parse(
            ".o { opacity: 0.5; } .c { width: 6px; height: 4px; background: #ff0000; opacity: 0.5; }",
        );
        let frame = render_frame(&document, &sheet, 10, 8);
        assert_ne!(frame.pixel(1, 1), Color::rgba(255, 128, 128, 255));
        let sheet = StyleSheet::parse(
            ".o { opacity: 1; } .c { width: 6px; height: 4px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 10, 8);
        assert_eq!(frame.pixel(1, 1), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn nested_positioned_ancestor_is_the_absolute_containing_block() {
        let document = parse(
            "<div class=\"outer\"><div class=\"middle\"><div class=\"abs\"></div></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".outer { position: relative; width: 200px; height: 100px; padding: 10px; } \
             .middle { margin-left: 30px; margin-top: 15px; padding: 5px; height: 50px; } \
             .abs { position: absolute; left: 5px; top: 7px; width: 30px; height: 20px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 240, 160);
        // The containing block is .outer's content box at (10, 10), not the
        // static .middle, so the box lands at (15, 17).
        assert_eq!(frame.pixel(15, 17), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(44, 36), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(14, 17), Color::WHITE);
        assert_eq!(frame.pixel(45, 37), Color::WHITE);
        assert_eq!(frame.pixel(50, 37), Color::WHITE);
    }

    #[test]
    fn inline_relative_offset_shifts_text_without_moving_the_line() {
        let control_doc = parse("<p><span>Shift</span> tail</p>");
        let shifted_doc = parse("<p><span class=\"shift\">Shift</span> tail</p>");
        let control = StyleSheet::parse("span { }");
        let sheet = StyleSheet::parse(
            ".shift { position: relative; left: 10px; top: 4px; background: #ff0000; }",
        );
        let control_texts = scene_text_nodes(&render_scene(&control_doc, &control, 200, 30));
        let shifted_texts = scene_text_nodes(&render_scene(&shifted_doc, &sheet, 200, 30));
        let find = |texts: &[(Rect, String, Color, i32)], name: &str| {
            texts.iter().find(|node| node.1 == name).unwrap().0
        };
        let control_shift = find(&control_texts, "Shift");
        let control_tail = find(&control_texts, "tail");
        let shifted_shift = find(&shifted_texts, "Shift");
        let shifted_tail = find(&shifted_texts, "tail");
        assert_eq!(shifted_shift.x, control_shift.x + 10);
        assert_eq!(shifted_shift.y, control_shift.y + 4);
        assert_eq!(
            shifted_tail.x, control_tail.x,
            "following text keeps its line position"
        );
        assert_eq!(shifted_tail.y, control_tail.y);
        let frame = render_frame(&shifted_doc, &sheet, 200, 30);
        // The span's background box moved with its run (below the glyphs).
        assert_eq!(
            frame.pixel(shifted_shift.x, shifted_shift.y + 7),
            Color::rgba(255, 0, 0, 255)
        );
    }

    #[test]
    fn calc_width_and_margin_resolve_against_the_containing_block() {
        let document = parse("<div class=\"box\"></div>");
        let sheet = StyleSheet::parse(
            ".box { width: calc(50% + 10px); margin-left: calc(100% - 70px); height: 4px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 100, 20);
        // width = 60, margin-left = 30 -> the box covers x 30..89.
        assert_eq!(frame.pixel(30, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(29, 1), Color::WHITE);
        assert_eq!(frame.pixel(89, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(90, 1), Color::WHITE);
    }

    #[test]
    fn em_rem_and_min_max_clamp_resolve_in_layout() {
        let document = parse("<html><body><div class=\"box\"></div></body></html>");
        let sheet = StyleSheet::parse(
            "html { font-size: 14px } .box { font-size: 21px; width: clamp(20px, 50%, 2em); margin-left: 1rem; height: 4px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 100, 20);
        // root 1rem=14px; 2em=42px; clamp(20, 50, 42)=42; x=14..56.
        assert_eq!(frame.pixel(14, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(55, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(56, 1), Color::WHITE);
        assert_eq!(frame.pixel(13, 1), Color::WHITE);

        let document = parse("<div class=\"box\"></div>");
        let sheet = StyleSheet::parse(
            ".box { width: min(100px, 50%); height: 4px; background: #00ff00; margin-left: max(10px, 2px); }",
        );
        let frame = render_frame(&document, &sheet, 100, 20);
        // width min(100, 50)=50; margin-left max(10,2)=10 -> x 10..59.
        assert_eq!(frame.pixel(10, 1), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(59, 1), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(60, 1), Color::WHITE);
    }

    #[test]
    fn named_grid_areas_place_items_in_their_cells() {
        let document = parse(
            "<div class=\"grid\"><div class=\"head\"></div><div class=\"nav\"></div><div class=\"main\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 20px 30px; grid-template-rows: 10px 20px; \
                     grid-template-areas: \"head head\" \"nav main\"; width: 50px; height: 30px; } \
             .head { grid-area: head; background: #ff0000; } \
             .nav { grid-area: nav; background: #00ff00; } \
             .main { grid-area: main; background: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 60, 40);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(49, 9), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 10), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(19, 29), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(20, 10), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(49, 29), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(50, 10), Color::WHITE);
        assert_eq!(frame.pixel(0, 30), Color::WHITE);
    }

    #[test]
    fn bidi_rtl_override_reverses_text() {
        let document = parse("<p class=\"r\">abc</p>");
        let sheet = StyleSheet::parse(".r { direction: rtl; unicode-bidi: bidi-override; }");
        let scene = render_scene(&document, &sheet, 60, 20);
        let texts = scene_text_nodes(&scene);
        assert_eq!(texts[0].1, "cba");
    }

    #[test]
    fn bidi_rtl_paragraph_orders_runs_and_reverses_hebrew() {
        let document = parse("<p class=\"r\">abc שלום</p>");
        let sheet = StyleSheet::parse(".r { direction: rtl; }");
        let scene = render_scene(&document, &sheet, 80, 20);
        let texts = scene_text_nodes(&scene);
        let latin = texts.iter().find(|(_, text, ..)| text == "abc").expect("latin run");
        let hebrew = texts
            .iter()
            .find(|(_, text, ..)| text == "םולש")
            .expect("reversed hebrew run");
        assert!(hebrew.0.x < latin.0.x, "the RTL run paints left of the LTR run");
        assert!(latin.0.x > 0, "the LTR run follows the RTL run");
    }

    #[test]
    fn bidi_plaintext_uses_first_strong_character() {
        let document = parse("<p class=\"p\">abc שלום</p>");
        let sheet = StyleSheet::parse(".p { unicode-bidi: plaintext; }");
        let scene = render_scene(&document, &sheet, 80, 20);
        let texts = scene_text_nodes(&scene);
        assert!(texts.iter().any(|(_, text, ..)| text == "abc"));
        assert!(texts.iter().any(|(_, text, ..)| text == "םולש"));
    }

    #[test]
    fn img_src_data_url_paints_the_decoded_image() {
        let mut bmp = Vec::new();
        bmp.extend_from_slice(b"BM");
        bmp.extend_from_slice(&58u32.to_le_bytes());
        bmp.extend_from_slice(&[0, 0, 0, 0]);
        bmp.extend_from_slice(&54u32.to_le_bytes());
        bmp.extend_from_slice(&40u32.to_le_bytes());
        bmp.extend_from_slice(&1i32.to_le_bytes());
        bmp.extend_from_slice(&1i32.to_le_bytes());
        bmp.extend_from_slice(&1u16.to_le_bytes());
        bmp.extend_from_slice(&24u16.to_le_bytes());
        bmp.extend_from_slice(&0u32.to_le_bytes());
        bmp.extend_from_slice(&4u32.to_le_bytes());
        bmp.extend_from_slice(&[0u8; 16]);
        bmp.extend_from_slice(&[0, 0, 255, 0]);
        let url = format!("data:image/bmp;base64,{}", jawn_web_core::pins::base64_encode(&bmp));
        let document = parse(&format!("<img width=\"4\" height=\"4\" src=\"{url}\">"));
        let frame = render_frame(&document, &StyleSheet::default(), 8, 8);
        assert_eq!(frame.pixel(2, 2), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn box_shadow_paints_behind_the_box() {
        let document = parse("<div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".b { width: 10px; height: 10px; background: #ff0000; box-shadow: 2px 3px #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(11, 12), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn linear_gradient_background_paints_stops() {
        let document = parse("<div class=\"g\"></div>");
        let sheet = StyleSheet::parse(
            ".g { width: 10px; height: 4px; background-image: linear-gradient(to right, #ff0000, #0000ff); }",
        );
        let frame = render_frame(&document, &sheet, 16, 8);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_ne!(frame.pixel(9, 0), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn sticky_position_offsets_like_relative() {
        let document = parse("<div class=\"s\"></div>");
        let sheet = StyleSheet::parse(
            ".s { position: sticky; top: 5px; width: 4px; height: 4px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 8, 12);
        assert_eq!(frame.pixel(0, 0), Color::WHITE);
        assert_eq!(frame.pixel(0, 5), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn per_side_border_colors_paint_each_edge() {
        let document = parse("<div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".b { width: 4px; height: 4px; border: 2px solid; border-top-color: #ff0000; border-bottom-color: #0000ff; }",
        );
        let frame = render_frame(&document, &sheet, 12, 12);
        assert_eq!(frame.pixel(3, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(3, 6), Color::rgba(0, 0, 255, 255));
    }

    #[test]
    fn transform_translate_offsets_a_block() {
        let document = parse("<div class=\"t\"></div>");
        let sheet = StyleSheet::parse(
            ".t { width: 4px; height: 4px; background: #ff0000; transform: translate(5px, 2px); }",
        );
        let frame = render_frame(&document, &sheet, 12, 8);
        assert_eq!(frame.pixel(1, 1), Color::WHITE);
        assert_eq!(frame.pixel(6, 3), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn transform_scale_rasterizes_around_origin() {
        let document = parse("<div class=\"s\"></div>");
        let sheet = StyleSheet::parse(
            ".s { margin: 2px; width: 10px; height: 10px; background: #ff0000; transform: scale(.5); }",
        );
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(
            frame.pixel(4, 4),
            Color::rgba(255, 0, 0, 255),
            "inside the half-size box"
        );
        assert_eq!(
            frame.pixel(8, 8),
            Color::rgba(255, 0, 0, 255),
            "the far corner still paints"
        );
        assert_eq!(frame.pixel(2, 2), Color::WHITE, "the old corner is empty");
        assert_eq!(frame.pixel(9, 9), Color::WHITE, "outside the scaled box");
        let document = parse("<div class=\"r\"></div>");
        let sheet = StyleSheet::parse(
            ".r { margin: 3px; width: 10px; height: 4px; background: #00ff00; transform: rotate(90deg); }",
        );
        let frame = render_frame(&document, &sheet, 24, 24);
        assert_eq!(
            frame.pixel(8, 4),
            Color::rgba(0, 255, 0, 255),
            "the rotated box stands tall"
        );
        assert_eq!(frame.pixel(3, 3), Color::WHITE, "the unrotated long edge is empty");
    }

    #[test]
    fn transform_scales_recorded_box_and_keeps_scene_nodes() {
        let document = parse("<div class=\"s\"></div>");
        let sheet = StyleSheet::parse(
            ".s { margin: 2px; width: 10px; height: 10px; background: #ff0000; transform: scale(.5); }",
        );
        let boxes = layout_element_boxes(&document, &sheet, 20, 20);
        let s = boxes.iter().find(|b| b.path == vec![0]).unwrap();
        // 2..12 scaled .5 around (7,7): 4.5..9.5 -> bounding box 4..10.
        assert_eq!((s.x, s.y, s.width, s.height), (4, 4, 6, 6));
        let scene = render_scene(&document, &sheet, 20, 20);
        let transformed: Vec<_> = scene
            .nodes()
            .filter(|(_, node)| node.transform.is_some())
            .collect();
        assert!(
            transformed.iter().any(|(_, node)| node.bounds.width == 10),
            "the scene keeps the real nodes and attaches the transform"
        );
    }

    #[test]
    fn table_rows_lay_out_cells_side_by_side() {
        let document = parse(
            "<table><tr><td class=\"a\">A</td><td class=\"b\">B</td></tr></table>",
        );
        let sheet = StyleSheet::parse(
            "table { width: 20px; } td.a { background: #ff0000; } td.b { background: #00ff00; }",
        );
        let frame = render_frame(&document, &sheet, 24, 12);
        assert_eq!(frame.pixel(1, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(15, 1), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn pseudo_elements_generate_before_and_after_content() {
        let document = parse("<div class=\"p\">mid</div>");
        let sheet = StyleSheet::parse(
            ".p::before { content: \"[\"; color: #ff0000; } \
             .p::after { content: \"]\"; color: #0000ff; }",
        );
        let scene = render_scene(&document, &sheet, 80, 20);
        let texts = scene_text_nodes(&scene);
        assert!(texts.iter().any(|(_, text, ..)| text == "["));
        assert!(texts.iter().any(|(_, text, ..)| text == "mid"));
        assert!(texts.iter().any(|(_, text, ..)| text == "]"));
    }

    #[test]
    fn supports_rules_apply_only_supported_conditions() {
        let sheet = StyleSheet::parse(
            "@supports (display: grid) { p { color: #0000ff; } } \
             @supports (bogus: 1) { p { color: #ff0000; } }",
        );
        let style = compute_style(
            &jawn_web_text::html::Element::new("p"),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(style.color, Color::rgba(0, 0, 255, 255));
    }

    #[test]
    fn background_image_data_url_paints_the_box() {
        let mut bmp = Vec::new();
        bmp.extend_from_slice(b"BM");
        bmp.extend_from_slice(&58u32.to_le_bytes());
        bmp.extend_from_slice(&[0, 0, 0, 0]);
        bmp.extend_from_slice(&54u32.to_le_bytes());
        bmp.extend_from_slice(&40u32.to_le_bytes());
        bmp.extend_from_slice(&1i32.to_le_bytes());
        bmp.extend_from_slice(&1i32.to_le_bytes());
        bmp.extend_from_slice(&1u16.to_le_bytes());
        bmp.extend_from_slice(&24u16.to_le_bytes());
        bmp.extend_from_slice(&0u32.to_le_bytes());
        bmp.extend_from_slice(&4u32.to_le_bytes());
        bmp.extend_from_slice(&[0u8; 16]);
        bmp.extend_from_slice(&[0, 0, 255, 0]);
        let url = format!("data:image/bmp;base64,{}", jawn_web_core::pins::base64_encode(&bmp));
        let document = parse("<div class=\"b\"></div>");
        let sheet = StyleSheet::parse(&format!(
            ".b {{ width: 4px; height: 4px; background-image: url(\"{url}\"); }}"
        ));
        let frame = render_frame(&document, &sheet, 8, 8);
        assert_eq!(frame.pixel(2, 2), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn background_image_repeat_position_and_size_paint() {
        let mut bmp = Vec::new();
        bmp.extend_from_slice(b"BM");
        bmp.extend_from_slice(&58u32.to_le_bytes());
        bmp.extend_from_slice(&[0, 0, 0, 0]);
        bmp.extend_from_slice(&54u32.to_le_bytes());
        bmp.extend_from_slice(&40u32.to_le_bytes());
        bmp.extend_from_slice(&1i32.to_le_bytes());
        bmp.extend_from_slice(&1i32.to_le_bytes());
        bmp.extend_from_slice(&1u16.to_le_bytes());
        bmp.extend_from_slice(&24u16.to_le_bytes());
        bmp.extend_from_slice(&0u32.to_le_bytes());
        bmp.extend_from_slice(&4u32.to_le_bytes());
        bmp.extend_from_slice(&[0u8; 16]);
        bmp.extend_from_slice(&[0, 0, 255, 0]);
        let url = format!("data:image/bmp;base64,{}", jawn_web_core::pins::base64_encode(&bmp));
        let document = parse("<div class=\"b\"></div>");

        let sheet = StyleSheet::parse(&format!(
            ".b {{ width: 4px; height: 4px; background-image: url(\"{url}\"); background-repeat: no-repeat; background-position: right bottom; }}"
        ));
        let frame = render_frame(&document, &sheet, 8, 8);
        assert_eq!(frame.pixel(3, 3), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 0), Color::WHITE);

        let sheet = StyleSheet::parse(&format!(
            ".b {{ width: 4px; height: 4px; background-image: url(\"{url}\"); background-repeat: no-repeat; background-position: 2px 1px; }}"
        ));
        let frame = render_frame(&document, &sheet, 8, 8);
        assert_eq!(frame.pixel(2, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 0), Color::WHITE);

        let sheet = StyleSheet::parse(&format!(
            ".b {{ width: 6px; height: 4px; background-image: url(\"{url}\"); background-size: 2px 2px; background-repeat: repeat-x; }}"
        ));
        let frame = render_frame(&document, &sheet, 8, 8);
        assert_eq!(frame.pixel(5, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 2), Color::WHITE);

        let sheet = StyleSheet::parse(&format!(
            ".b {{ width: 4px; height: 4px; background-image: url(\"{url}\"); background-size: cover; background-repeat: no-repeat; }}"
        ));
        let frame = render_frame(&document, &sheet, 8, 8);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(3, 3), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn letter_and_word_spacing_change_text_positions() {
        let document = parse("<p class=\"ls\">AB</p>");
        let sheet = StyleSheet::parse(".ls { margin: 0; letter-spacing: 2px; }");
        let texts = scene_text_nodes(&render_scene(&document, &sheet, 60, 20));
        assert_eq!(texts.len(), 2);
        assert_eq!(
            texts[1].0.x - texts[0].0.x,
            jawn_ui::text_size("A", 1).0 + 2
        );
        let spaced = parse("<p class=\"ws\">A B</p>");
        let plain = parse("<p>A B</p>");
        let sheet = StyleSheet::parse(".ws { margin: 0; word-spacing: 4px; }");
        let a = scene_text_nodes(&render_scene(&plain, &StyleSheet::default(), 60, 20));
        let b = scene_text_nodes(&render_scene(&spaced, &sheet, 60, 20));
        assert!(b[1].0.x > a[1].0.x);
    }

    #[test]
    fn text_shadow_and_bold_paint_extra_glyph_nodes() {
        let document = parse("<p class=\"s\">A</p>");
        let sheet = StyleSheet::parse(
            ".s { margin: 0; color: #000000; text-shadow: 2px 1px #ff0000; font-weight: bold; }",
        );
        let texts = scene_text_nodes(&render_scene(&document, &sheet, 40, 20));
        assert_eq!(texts.len(), 3);
        assert!(texts
            .iter()
            .any(|(_, _, color, _)| *color == Color::rgba(255, 0, 0, 255)));
    }

    #[test]
    fn z_index_orders_absolute_children() {
        let document = parse(
            "<div class=\"a\"></div><div class=\"b\"></div>",
        );
        let sheet = StyleSheet::parse(
            ".a { position: absolute; top: 0; left: 0; width: 10px; height: 10px; background: #00ff00; z-index: 2; } \
             .b { position: absolute; top: 0; left: 0; width: 10px; height: 10px; background: #ff0000; z-index: 1; }",
        );
        let frame = render_frame(&document, &sheet, 12, 12);
        assert_eq!(frame.pixel(2, 2), Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn flex_align_content_distributes_wrapped_lines() {
        let document = parse(
            "<div class=\"f\"><div class=\"i\"></div><div class=\"i\"></div><div class=\"i\"></div><div class=\"i\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".f { display: flex; flex-wrap: wrap; width: 20px; height: 30px; align-content: space-between; } \
             .i { width: 10px; height: 4px; background: #ff0000; }",
        );
        let frame = render_frame(&document, &sheet, 24, 36);
        assert_eq!(frame.pixel(0, 1), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(0, 10), Color::WHITE);
        assert_eq!(frame.pixel(0, 27), Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn grid_auto_flow_column_places_items_down_columns() {
        let document = parse(
            "<div class=\"g\"><div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div><div class=\"d\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".g { display: grid; grid-auto-flow: column; grid-template-columns: 10px 10px; \
             grid-template-rows: 10px 10px; width: 20px; height: 20px; } \
             .a { background: #ff0000; } .b { background: #00ff00; } \
             .c { background: #0000ff; } .d { background: #ffff00; }",
        );
        let frame = render_frame(&document, &sheet, 20, 20);
        assert_eq!(frame.pixel(5, 5), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(5, 15), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(15, 5), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(15, 15), Color::rgba(255, 255, 0, 255));
    }

    #[test]
    fn repeat_auto_fit_expands_to_fill_the_track_width() {
        let document = parse(
            "<div class=\"g\"><div class=\"a\"></div><div class=\"b\"></div><div class=\"c\"></div><div class=\"d\"></div></div>",
        );
        let sheet = StyleSheet::parse(
            ".g { display: grid; width: 100px; grid-template-columns: repeat(auto-fit, 25px); } \
             .g > div { height: 10px; } \
             .a { background: #ff0000; } .b { background: #00ff00; } \
             .c { background: #0000ff; } .d { background: #ffff00; }",
        );
        let frame = render_frame(&document, &sheet, 100, 10);
        assert_eq!(frame.pixel(5, 5), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(30, 5), Color::rgba(0, 255, 0, 255));
        assert_eq!(frame.pixel(55, 5), Color::rgba(0, 0, 255, 255));
        assert_eq!(frame.pixel(80, 5), Color::rgba(255, 255, 0, 255));
    }

    #[test]
    fn vertical_align_offsets_inline_blocks_by_length_and_percentage() {
        let document = parse(
            "<div>Hi<span class=\"base\"></span><span class=\"up\"></span><span class=\"down\"></span><span class=\"half\"></span></div>",
        );
        let sheet = StyleSheet::parse(
            ".base { display: inline-block; width: 6px; height: 6px; background: #0000ff; } \
             .up { display: inline-block; width: 6px; height: 6px; background: #ff0000; vertical-align: 4px; } \
             .down { display: inline-block; width: 6px; height: 6px; background: #00ff00; vertical-align: -2px; } \
             .half { display: inline-block; width: 6px; height: 6px; background: #ff00ff; vertical-align: 50%; }",
        );
        let scene = render_scene(&document, &sheet, 120, 30);
        let y_of = |color: Color| {
            scene
                .nodes()
                .find(|(_, node)| {
                    node.color == color && matches!(node.paint, jawn_ui::Paint::Fill)
                })
                .map(|(_, node)| node.bounds.y)
                .expect("fill node")
        };
        let base = y_of(Color::rgba(0, 0, 255, 255));
        assert_eq!(y_of(Color::rgba(255, 0, 0, 255)), base - 4);
        assert_eq!(y_of(Color::rgba(0, 255, 0, 255)), base + 2);
        assert_eq!(y_of(Color::rgba(255, 0, 255, 255)), base - 4);
    }

    fn style_of_markup(markup: &str, css: &str) -> ComputedStyle {
        let document = parse(markup);
        let sheet = StyleSheet::parse(css);
        let element = document
            .children
            .iter()
            .find_map(|node| match node {
                jawn_web_text::html::Node::Element(element) => Some(element.clone()),
                jawn_web_text::html::Node::Text(_) => None,
            })
            .expect("element");
        let parent = ComputedStyle::initial();
        compute_style(&element, &[], &parent, &sheet)
    }

    #[test]
    fn parses_object_fit_object_position_background_clip_tab_size_and_hyphens() {
        let style = style_of_markup(
            "<div class=\"a\">x</div>",
            ".a { object-fit: contain; object-position: left top; background-clip: content-box; tab-size: 4; hyphens: none; }",
        );
        assert_eq!(style.object_fit, ObjectFit::Contain);
        assert_eq!(style.object_position, (Length::Percent(0), Length::Percent(0)));
        assert_eq!(style.background_clip, BackgroundClip::ContentBox);
        assert_eq!(style.tab_size, TabSize::Spaces(4));
        assert_eq!(style.hyphens, Hyphens::None);
        let style = style_of_markup(
            "<div class=\"b\">x</div>",
            ".b { object-fit: cover; object-position: 25% 75%; background-clip: padding-box; tab-size: 12px; hyphens: manual; }",
        );
        assert_eq!(style.object_fit, ObjectFit::Cover);
        assert_eq!(style.object_position, (Length::Percent(25), Length::Percent(75)));
        assert_eq!(style.background_clip, BackgroundClip::PaddingBox);
        assert_eq!(style.tab_size, TabSize::Pixels(12));
        assert_eq!(style.hyphens, Hyphens::Manual);
    }

    #[test]
    fn layout_places_replaced_elements_with_object_fit_and_position() {
        let style = style_of_markup(
            "<img class=\"fit\">",
            ".fit { object-fit: contain; object-position: 100% 50%; }",
        );
        let box_rect = Rect::new(0, 0, 8, 4);
        let contained = object_fit_rect(&style, box_rect, 2, 4);
        assert_eq!((contained.width, contained.height), (2, 4));
        assert_eq!((contained.x, contained.y), (6, 0));

        let style = style_of_markup("<img class=\"c\">", ".c { object-fit: cover; }");
        let covered = object_fit_rect(&style, box_rect, 2, 4);
        assert_eq!((covered.width, covered.height), (8, 16));
        assert_eq!(covered.x, 0);

        let style = style_of_markup(
            "<img class=\"n\">",
            ".n { object-fit: none; object-position: left top; }",
        );
        let natural = object_fit_rect(&style, box_rect, 20, 30);
        assert_eq!((natural.width, natural.height), (20, 30));
        assert_eq!((natural.x, natural.y), (0, 0));

        let style = style_of_markup(
            "<img class=\"w\">",
            ".w { object-fit: cover; object-position: center; }",
        );
        let wide = object_fit_rect(&style, Rect::new(0, 0, 8, 8), 4, 1);
        assert_eq!((wide.width, wide.height), (32, 8));
        assert_eq!(
            (wide.x, wide.y),
            (-12, 0),
            "a cover crop over a wide picture is centred, not pinned to the top-left"
        );
        let tall = object_fit_rect(&style, Rect::new(0, 0, 8, 8), 1, 4);
        assert_eq!((tall.x, tall.y), (0, -12), "and a tall one is centred vertically");
    }

    #[test]
    fn layout_clips_background_to_the_selected_box() {
        let document = parse("<div class=\"box\">Hi</div>");
        let sheet = StyleSheet::parse(
            ".box { width: 10px; height: 10px; background: #ff0000; border: 2px solid #000000; padding: 2px; background-clip: content-box; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 0, 0, 255), "border paints at the edge");
        assert_eq!(frame.pixel(3, 3), Color::WHITE, "padding box is not painted");
        assert_eq!(frame.pixel(5, 5), Color::rgba(255, 0, 0, 255), "content box is painted");
        let sheet = StyleSheet::parse(
            ".box { width: 10px; height: 10px; background: #00ff00; border: 2px solid #000000; padding: 2px; background-clip: padding-box; }",
        );
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(frame.pixel(3, 3), Color::rgba(0, 255, 0, 255), "padding box painted");
        assert_eq!(frame.pixel(0, 0), Color::rgba(0, 0, 0, 255), "border paints on top");
    }

    #[test]
    fn layout_expands_tabs_with_tab_size_in_measure_and_paint() {
        let document = parse("<div class=\"t\">a\tb</div>");
        let sheet = StyleSheet::parse(".t { tab-size: 4; white-space: pre; }");
        let scene = render_scene(&document, &sheet, 80, 20);
        let texts = scene_text_nodes(&scene);
        let painted: String = texts.iter().map(|(_, text, _, _)| text.clone()).collect();
        assert_eq!(painted, "a   b");
        let wide = StyleSheet::parse(".t { tab-size: 8; white-space: pre; }");
        let scene = render_scene(&document, &wide, 80, 20);
        let texts = scene_text_nodes(&scene);
        let painted: String = texts.iter().map(|(_, text, _, _)| text.clone()).collect();
        assert_eq!(painted, "a       b");
        let expanded = text::expand_tabs("a\tb", 1, 14);
        assert!(expanded.starts_with("a ") && expanded.ends_with('b'), "{expanded:?}");
        assert!(expanded.len() > 3);
    }

    #[test]
    fn layout_hyphens_none_disables_soft_hyphen_breaks() {
        let style_none = style_of_markup(
            "<div class=\"n\">x</div>",
            ".n { hyphens: none; }",
        );
        let style_manual = style_of_markup(
            "<div class=\"m\">x</div>",
            ".m { hyphens: manual; }",
        );
        let soft = "foo\u{00ad}bar";
        let stripped = styled_inline_text(soft, &style_none);
        assert_eq!(stripped, "foobar");
        let kept = styled_inline_text(soft, &style_manual);
        assert_eq!(kept, soft);
        let document = parse(&format!("<div class=\"n\">{soft}</div>"));
        let sheet = StyleSheet::parse(".n { width: 40px; hyphens: none; }");
        let scene = render_scene(&document, &sheet, 40, 20);
        let joined: String = scene_text_nodes(&scene)
            .iter()
            .map(|(_, text, _, _)| text.clone())
            .collect();
        assert!(!joined.contains('\u{00ad}'), "soft hyphens stripped: {joined:?}");
    }

    #[test]
    fn body_background_propagates_to_the_canvas() {
        let document = parse(
            "<style>body { background: #17110a; margin: 0; }</style><body><p>Hi</p></body>",
        );
        let sheet = StyleSheet::parse(&document_text(&document));
        let frame = render_frame(&document, &sheet, 40, 40);
        assert_eq!(
            frame.pixel(39, 39),
            Color::rgba(23, 17, 10, 255),
            "body background fills the canvas, not just the body box"
        );
    }

    #[test]
    fn whitespace_between_blocks_makes_no_line_box() {
        // Leading/trailing newlines in the Manager template made empty 8px
        // line boxes that pushed html/body/#desk down (job 00000468).
        let document = parse(
            "<!doctype html>\n<html>\n<head><style>#x { width: 10px; height: 10px; background: #ff0000; }</style></head>\n<body>\n<div id=\"x\"></div>\n</body>\n</html>",
        );
        let sheet = StyleSheet::parse(&document_text(&document));
        let frame = render_frame(&document, &sheet, 40, 30);
        assert_eq!(
            frame.pixel(5, 5),
            Color::rgba(255, 0, 0, 255),
            "whitespace-only text between blocks must not push the first block down"
        );
    }

    #[test]
    fn absolute_without_positioned_ancestor_uses_the_viewport() {
        let document = parse(
            "<body><div style=\"position:absolute;left:0;top:0;width:10px;height:10px;background:#00ff00\"></div></body>",
        );
        let frame = render_frame(&document, &StyleSheet::default(), 40, 30);
        assert_eq!(
            frame.pixel(5, 5),
            Color::rgba(0, 255, 0, 255),
            "an absolute box with no positioned ancestor anchors at the viewport (0,0)"
        );
    }

    #[test]
    fn a_canvas_without_a_picture_shows_what_is_behind_it() {
        let document = parse(
            "<style>body { background: #ff0000; margin: 0; }</style><body><canvas width=\"20\" height=\"10\"></canvas></body>",
        );
        let sheet = StyleSheet::parse(&document_text(&document));
        let frame = render_frame(&document, &sheet, 40, 20);
        assert_eq!(
            frame.pixel(5, 5),
            Color::rgba(255, 0, 0, 255),
            "a canvas with no picture is transparent, not a grey box"
        );
    }

    #[test]
    fn fixed_left_right_and_top_bottom_stretch_the_box() {
        let document = parse(
            "<style>#bar { position: fixed; left: 0; right: 0; top: 0; bottom: 0; background: #ff0000; }</style><body><div id=\"bar\"></div></body>",
        );
        let sheet = StyleSheet::parse(&document_text(&document));
        let frame = render_frame(&document, &sheet, 50, 30);
        assert_eq!(frame.pixel(0, 0), Color::rgba(255, 0, 0, 255));
        assert_eq!(
            frame.pixel(49, 0),
            Color::rgba(255, 0, 0, 255),
            "left:0 right:0 stretches the box across the viewport"
        );
        assert_eq!(
            frame.pixel(25, 29),
            Color::rgba(255, 0, 0, 255),
            "top:0 bottom:0 stretches the box down the viewport"
        );
    }

    #[test]
    fn img_src_and_background_paint_from_the_image_cache() {
        let mut bmp = Vec::new();
        bmp.extend_from_slice(b"BM");
        bmp.extend_from_slice(&58u32.to_le_bytes());
        bmp.extend_from_slice(&[0, 0, 0, 0]);
        bmp.extend_from_slice(&54u32.to_le_bytes());
        bmp.extend_from_slice(&40u32.to_le_bytes());
        bmp.extend_from_slice(&1i32.to_le_bytes());
        bmp.extend_from_slice(&1i32.to_le_bytes());
        bmp.extend_from_slice(&1u16.to_le_bytes());
        bmp.extend_from_slice(&24u16.to_le_bytes());
        bmp.extend_from_slice(&0u32.to_le_bytes());
        bmp.extend_from_slice(&4u32.to_le_bytes());
        bmp.extend_from_slice(&[0u8; 16]);
        bmp.extend_from_slice(&[0, 0, 255, 0]);
        let icon = crate::image_decode::decode_image(&bmp, None).unwrap();
        let cache = ImageCache::new();
        cache.insert("/icons/sets/outline/trash.svg", Some(icon));

        let document = parse("<img width=\"4\" height=\"4\" src=\"/icons/sets/outline/trash.svg\">");
        let sheet = StyleSheet::parse("img { margin: 0; }");
        let frame = render_frame_with_images(&document, &sheet, 8, 8, None, Some(&cache));
        assert_eq!(frame.pixel(2, 2), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(6, 2), Color::WHITE);

        let document = parse("<div class=\"b\"></div>");
        let sheet = StyleSheet::parse(
            ".b { width: 4px; height: 4px; background-image: url(\"/icons/sets/outline/trash.svg\"); }",
        );
        let frame = render_frame_with_images(&document, &sheet, 8, 8, None, Some(&cache));
        assert_eq!(frame.pixel(2, 2), Color::rgba(255, 0, 0, 255));
        assert_eq!(frame.pixel(6, 2), Color::WHITE);

        let document = parse(
            "<body style=\"margin:0;background:#0000ff\"><img width=\"4\" height=\"4\" src=\"/icons/missing.svg\"></body>",
        );
        let frame = render_frame_with_images(&document, &sheet, 8, 8, None, Some(&cache));
        assert_eq!(
            frame.pixel(2, 2),
            Color::rgba(0, 0, 255, 255),
            "an unpainted img box shows the page behind it, not a grey placeholder"
        );
    }

    #[test]
    fn svg_child_elements_get_viewbox_and_transform_boxes() {
        let document = parse(
            "<svg id=\"s\" width=\"100\" height=\"100\" viewBox=\"0 0 200 200\">\
               <g id=\"grp\" transform=\"translate(10,20)\">\
                 <rect id=\"r\" x=\"0\" y=\"0\" width=\"40\" height=\"20\"/>\
                 <circle id=\"c\" cx=\"100\" cy=\"50\" r=\"10\"/>\
               </g>\
               <path id=\"p\" d=\"M 10 10 L 50 10 L 50 30 Z\"/>\
               <defs><rect id=\"hidden\" width=\"40\" height=\"20\"/></defs>\
             </svg>",
        );
        let sheet = StyleSheet::parse("body { margin: 0; }");
        let boxes = layout_element_boxes(&document, &sheet, 200, 200);
        let svg = boxes.iter().find(|b| b.path == vec![0]).unwrap();
        assert_eq!((svg.width, svg.height), (100, 100), "the svg viewport box");
        let (sx, sy) = (svg.x, svg.y);
        // viewBox 200 user units into 100 px: scale 0.5. The group translates
        // by (10,20) user units -> (5,10) px; the rect 40x20 -> 20x10 px.
        let r = boxes.iter().find(|b| b.path == vec![0, 0, 0]).unwrap();
        assert_eq!((r.x - sx, r.y - sy, r.width, r.height), (5, 10, 20, 10));
        let c = boxes.iter().find(|b| b.path == vec![0, 0, 1]).unwrap();
        // centre (100,50) + (10,20) = (110,70) user -> (55,35) px, r=10 -> 5 px.
        assert_eq!((c.x - sx, c.y - sy, c.width, c.height), (50, 30, 10, 10));
        let p = boxes.iter().find(|b| b.path == vec![0, 1]).unwrap();
        assert_eq!((p.x - sx, p.y - sy, p.width, p.height), (5, 5, 20, 10));
        assert!(
            boxes.iter().all(|b| b.path != vec![0, 2, 0]),
            "a defs subtree is not rendered and gets no box"
        );
    }

    #[test]
    fn inline_spans_and_br_get_their_own_boxes() {
        let document = parse(
            "<div id=\"box\"><span id=\"s\">hi</span><span id=\"empty\"></span><br><span id=\"t\">there</span></div>",
        );
        let sheet = StyleSheet::parse("#box { font-size: 14px; line-height: 20px; }");
        let boxes = layout_element_boxes(&document, &sheet, 200, 200);
        let s = boxes.iter().find(|b| b.path == vec![0, 0]).unwrap();
        assert!(s.width > 0, "an inline span with text gets its own box");
        assert_eq!(s.height, 20, "the span box is its line height");
        let empty = boxes.iter().find(|b| b.path == vec![0, 1]).unwrap();
        assert_eq!(
            (empty.width, empty.height),
            (0, 20),
            "an empty span is a zero-width line-height box"
        );
        let br = boxes.iter().find(|b| b.path == vec![0, 2]).unwrap();
        assert_eq!(
            (br.width, br.height),
            (0, 20),
            "a br is a zero-width line-height box"
        );
        let t = boxes.iter().find(|b| b.path == vec![0, 3]).unwrap();
        assert!(t.y >= s.y, "the span after the br sits on a later line");
    }
}
