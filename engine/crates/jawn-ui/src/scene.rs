//! The retained scene: nodes in paint order, damage records and idle detection.
//!
//! A node is a filled rectangle for this first slice. Mutations record the
//! union of the bounds they touched; a frame is produced only when something
//! changed, and `render` leaves the target untouched when the scene is idle.
//! Later slices add trees/clips, textures, text and a wgpu backend without
//! changing the damage contract.

use std::sync::Arc;

use crate::geometry::Rect;
use crate::image::ImageData;
use crate::pixel::Color;
use crate::renderer::RenderTarget;
use crate::shape;
use crate::text;

/// A stable identity for one node in a scene.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct NodeId(u32);

impl NodeId {
    pub fn index(self) -> u32 {
        self.0
    }
}

/// One retained scene node. The bounds stay the damage-tracking contract;
/// `paint` selects how the node fills them. An optional affine `transform`
/// maps the node's local coordinates to output pixels (layout keeps the
/// untransformed bounds so hit/test and actions stay on the real geometry).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Node {
    pub bounds: Rect,
    pub color: Color,
    pub visible: bool,
    pub paint: Paint,
    /// Manager action emitted when this node is pressed.
    pub action: Option<String>,
    /// Stable state-item identity the action names as its target.
    pub item_id: Option<String>,
    /// Optional clip rectangle (list rows, inline fields); hit-testing and
    /// painting both honour it.
    pub clip: Option<Rect>,
    /// Optional per-corner radii for `clip` (`[top-left, top-right,
    /// bottom-right, bottom-left]`): a picture clipped to a rounded frame.
    pub clip_radii: Option<[i32; 4]>,
    /// Optional affine transform around the node's own coordinate space.
    pub transform: Option<crate::geometry::Affine2D>,
}

/// The kinds of mark one node can paint.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Paint {
    Fill,
    RoundedRect { radii: [i32; 4] },
    Circle,
    Text { text: String, scale: i32 },
    Image { data: Arc<ImageData> },
}

impl Node {
    pub fn fill(bounds: Rect, color: Color) -> Node {
        Node {
            bounds,
            color,
            visible: true,
            paint: Paint::Fill,
            action: None,
            item_id: None,
            clip: None,
            clip_radii: None,
            transform: None,
        }
    }

    pub fn rounded(bounds: Rect, radius: i32, color: Color) -> Node {
        Node::rounded_corners(bounds, [radius; 4], color)
    }

    /// A rounded rectangle with per-corner radii
    /// `[top-left, top-right, bottom-right, bottom-left]`.
    pub fn rounded_corners(bounds: Rect, radii: [i32; 4], color: Color) -> Node {
        Node {
            paint: Paint::RoundedRect { radii },
            ..Node::fill(bounds, color)
        }
    }

    pub fn circle(bounds: Rect, color: Color) -> Node {
        Node {
            paint: Paint::Circle,
            ..Node::fill(bounds, color)
        }
    }

    pub fn text(bounds: Rect, text: &str, color: Color, scale: i32) -> Node {
        Node {
            paint: Paint::Text {
                text: text.to_string(),
                scale: scale.max(1),
            },
            ..Node::fill(bounds, color)
        }
    }

    pub fn image(bounds: Rect, data: ImageData) -> Node {
        Node {
            paint: Paint::Image {
                data: Arc::new(data),
            },
            ..Node::fill(bounds, Color::TRANSPARENT)
        }
    }

    pub fn with_clip(mut self, clip: Rect) -> Node {
        self.clip = Some(clip);
        self
    }

    pub fn with_clip_radii(mut self, radii: [i32; 4]) -> Node {
        self.clip_radii = Some(radii);
        self
    }

    pub fn with_action(mut self, action: &str) -> Node {
        self.action = Some(action.to_string());
        self
    }

    pub fn with_item_id(mut self, id: &str) -> Node {
        self.item_id = Some(id.to_string());
        self
    }

    pub fn with_transform(mut self, transform: crate::geometry::Affine2D) -> Node {
        self.transform = Some(transform);
        self
    }

    /// The output-pixel rectangle the node actually paints, including its
    /// transform (used for damage and redraws).
    pub fn visual_bounds(&self) -> Rect {
        match self.transform {
            Some(transform) => transform.map_rect(self.bounds),
            None => self.bounds,
        }
    }
}

/// The retained scene, painted in insertion order (later nodes are on top).
#[derive(Clone, Debug, Default)]
pub struct Scene {
    nodes: Vec<Option<Node>>,
    damage: Option<Rect>,
}

impl Scene {
    pub fn new() -> Scene {
        Scene::default()
    }

    /// Add a node above the existing nodes; returns its id.
    pub fn insert(&mut self, node: Node) -> NodeId {
        let id = NodeId(self.nodes.len() as u32);
        if node.visible {
            self.add_damage(node.visual_bounds());
        }
        self.nodes.push(Some(node));
        id
    }

    pub fn node(&self, id: NodeId) -> Option<&Node> {
        self.nodes
            .get(id.0 as usize)
            .and_then(|entry| entry.as_ref())
    }

    /// Replace a node's contents, damaging the old and new visible bounds.
    pub fn replace(&mut self, id: NodeId, node: Node) -> bool {
        let index = id.0 as usize;
        let (old_bounds, new_bounds) = match self.nodes.get(index) {
            None => return false,
            Some(entry) => (
                entry
                    .as_ref()
                    .and_then(|old| if old.visible { Some(old.visual_bounds()) } else { None }),
                if node.visible {
                    Some(node.visual_bounds())
                } else {
                    None
                },
            ),
        };
        self.nodes[index] = Some(node);
        if let Some(bounds) = old_bounds {
            self.add_damage(bounds);
        }
        if let Some(bounds) = new_bounds {
            self.add_damage(bounds);
        }
        true
    }

    /// Show or hide a node, damaging its bounds when it changes visibility.
    pub fn set_visible(&mut self, id: NodeId, visible: bool) -> bool {
        let index = id.0 as usize;
        let bounds = {
            let Some(Some(node)) = self.nodes.get_mut(index) else {
                return false;
            };
            if node.visible == visible {
                return false;
            }
            node.visible = visible;
            node.visual_bounds()
        };
        self.add_damage(bounds);
        true
    }

    /// Remove a node, damaging its visible bounds.
    pub fn remove(&mut self, id: NodeId) -> Option<Node> {
        let index = id.0 as usize;
        let entry = self.nodes.get_mut(index)?;
        let removed = entry.take()?;
        if removed.visible {
            self.add_damage(removed.visual_bounds());
        }
        Some(removed)
    }

    /// Iterate live nodes in paint order.
    pub fn nodes(&self) -> impl Iterator<Item = (NodeId, &Node)> {
        self.nodes
            .iter()
            .enumerate()
            .filter_map(|(index, entry)| entry.as_ref().map(|node| (NodeId(index as u32), node)))
    }

    /// Topmost visible node containing `(x, y)`, if any.
    pub fn hit_test(&self, x: i32, y: i32) -> Option<NodeId> {
        self.nodes
            .iter()
            .enumerate()
            .rev()
            .find_map(|(index, entry)| match entry {
                Some(node) if node.visible && node_hit(node, x, y) => {
                    Some(NodeId(index as u32))
                }
                _ => None,
            })
    }

    /// Remove every node, damaging their visible bounds.
    pub fn clear(&mut self) {
        let mut damage: Option<Rect> = None;
        for entry in &mut self.nodes {
            if let Some(node) = entry.take() {
                if node.visible {
                    damage = Some(match damage {
                        Some(current) => current.union(node.visual_bounds()),
                        None => node.visual_bounds(),
                    });
                }
            }
        }
        if let Some(rect) = damage {
            self.add_damage(rect);
        }
    }

    /// True when the scene changed since the last frame.
    pub fn needs_frame(&self) -> bool {
        self.damage.is_some()
    }

    /// The accumulated damage since the last frame, if any.
    pub fn damage(&self) -> Option<Rect> {
        self.damage
    }

    /// Take the accumulated damage, clearing the frame request.
    pub fn take_damage(&mut self) -> Option<Rect> {
        self.damage.take()
    }

    /// Mark a region dirty without changing nodes (resize or expose).
    pub fn invalidate(&mut self, rect: Rect) {
        self.add_damage(rect);
    }

    /// Paint every visible node into the target, ignoring the damage state.
    ///
    /// Callers that already claimed the frame's damage (the host, the GPU
    /// backend) use this; `render` is the CPU convenience that claims damage
    /// itself.
    pub fn paint<R: RenderTarget + ?Sized>(&self, target: &mut R) {
        target.clear(Color::TRANSPARENT);
        self.paint_nodes(target);
    }

    /// Paint only `damage`: clear that rectangle and clip every node to it.
    ///
    /// Pixels outside `damage` keep whatever the target already held, so the
    /// CPU fallback repaints only dirty regions. `paint` remains the full-frame
    /// form for backends that render the whole scene (the GPU readback path).
    pub fn paint_damage<R: RenderTarget + ?Sized>(&self, target: &mut R, damage: Rect) {
        if damage.is_empty() {
            return;
        }
        target.clear_rect(damage, Color::TRANSPARENT);
        let mut clipped = ClippedTarget {
            inner: target,
            clip: damage,
            radii: None,
        };
        self.paint_nodes(&mut clipped);
    }

    fn paint_nodes<R: RenderTarget + ?Sized>(&self, target: &mut R) {
        for (_, node) in self.nodes() {
            if !node.visible {
                continue;
            }
            match node.transform {
                Some(transform) => {
                    let mut transformed = TransformTarget {
                        inner: target,
                        transform,
                        clip: node.clip,
                    };
                    paint_node(&mut transformed, node);
                }
                None => match node.clip {
                    Some(clip) => {
                        let mut clipped = ClippedTarget {
                            inner: target,
                            clip,
                            radii: node.clip_radii,
                        };
                        paint_node(&mut clipped, node);
                    }
                    None => paint_node(target, node),
                },
            }
        }
    }

    /// Render one frame through any backend target if anything changed;
    /// returns false when idle.
    ///
    /// This is the whole-target convenience for a fresh target or a backend
    /// that renders the full scene. The CPU `Host` path calls `paint_damage`
    /// with the claimed damage rectangle so only dirty pixels are repainted.
    pub fn render<R: RenderTarget + ?Sized>(&mut self, target: &mut R) -> bool {
        if self.damage.is_none() {
            return false;
        }
        self.paint(target);
        self.damage = None;
        true
    }

    fn add_damage(&mut self, rect: Rect) {
        if rect.is_empty() {
            return;
        }
        self.damage = Some(match self.damage {
            Some(current) => current.union(rect),
            None => rect,
        });
    }
}

fn node_hit(node: &Node, x: i32, y: i32) -> bool {
    match node.transform {
        None => {
            node.bounds.contains(x, y)
                && node.clip.map_or(true, |clip| clip.contains(x, y))
        }
        Some(transform) => {
            let Some(inverse) = transform.invert() else {
                return false;
            };
            let (lx, ly) = inverse.apply(x as f64 + 0.5, y as f64 + 0.5);
            let inside = lx >= node.bounds.x as f64
                && lx < node.bounds.right() as f64
                && ly >= node.bounds.y as f64
                && ly < node.bounds.bottom() as f64;
            let clipped = node.clip.map_or(true, |clip| {
                lx >= clip.x as f64
                    && lx < clip.right() as f64
                    && ly >= clip.y as f64
                    && ly < clip.bottom() as f64
            });
            inside && clipped
        }
    }
}

/// A target that maps local fill rectangles through a node's affine transform
/// into the output pixels (and honours the node's local clip first).
struct TransformTarget<'a, R: RenderTarget + ?Sized> {
    inner: &'a mut R,
    transform: crate::geometry::Affine2D,
    clip: Option<Rect>,
}

impl<R: RenderTarget + ?Sized> RenderTarget for TransformTarget<'_, R> {
    fn clear(&mut self, _color: Color) {}

    fn clear_rect(&mut self, _rect: Rect, _color: Color) {}

    fn fill_rect(&mut self, rect: Rect, color: Color) {
        let rect = match self.clip {
            Some(clip) => rect.intersect(clip),
            None => rect,
        };
        if rect.is_empty() {
            return;
        }
        paint_transformed_rect(self.inner, rect, self.transform, color);
    }
}

/// Paint one local rectangle through `transform` into `target`. Axis-aligned
/// transforms stay a single destination fill; rotated shapes scan-convert the
/// transformed quad one row at a time.
fn paint_transformed_rect<R: RenderTarget + ?Sized>(
    target: &mut R,
    rect: Rect,
    transform: crate::geometry::Affine2D,
    color: Color,
) {
    if transform.is_axis_aligned() {
        let x0 = transform.a as f64 * rect.x as f64 / 1000.0 + transform.e as f64 / 1000.0;
        let x1 = transform.a as f64 * rect.right() as f64 / 1000.0 + transform.e as f64 / 1000.0;
        let y0 = transform.d as f64 * rect.y as f64 / 1000.0 + transform.f as f64 / 1000.0;
        let y1 =
            transform.d as f64 * rect.bottom() as f64 / 1000.0 + transform.f as f64 / 1000.0;
        // A destination pixel is covered when its centre maps inside the
        // transformed rectangle, matching the nearest-neighbour sampler the
        // scene transform replaces.
        let left = (x0.min(x1) - 0.5).ceil() as i32;
        let right = (x0.max(x1) - 0.5).ceil() as i32;
        let top = (y0.min(y1) - 0.5).ceil() as i32;
        let bottom = (y0.max(y1) - 0.5).ceil() as i32;
        if right > left && bottom > top {
            target.fill_rect(Rect::new(left, top, right - left, bottom - top), color);
        }
        return;
    }
    let corners = [
        transform.apply(rect.x as f64, rect.y as f64),
        transform.apply(rect.right() as f64, rect.y as f64),
        transform.apply(rect.right() as f64, rect.bottom() as f64),
        transform.apply(rect.x as f64, rect.bottom() as f64),
    ];
    let min_y = corners
        .iter()
        .map(|(_, y)| *y)
        .fold(f64::INFINITY, f64::min)
        .floor() as i32;
    let max_y = corners
        .iter()
        .map(|(_, y)| *y)
        .fold(f64::NEG_INFINITY, f64::max)
        .ceil() as i32;
    for y in min_y..max_y {
        let sample = y as f64 + 0.5;
        let mut xs: Vec<f64> = Vec::with_capacity(4);
        for index in 0..4 {
            let (x1, y1) = corners[index];
            let (x2, y2) = corners[(index + 1) % 4];
            if (y1 <= sample && y2 > sample) || (y2 <= sample && y1 > sample) {
                let t = (sample - y1) / (y2 - y1);
                xs.push(x1 + (x2 - x1) * t);
            }
        }
        xs.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
        for pair in xs.chunks(2) {
            if pair.len() == 2 {
                let left = pair[0].floor() as i32;
                let right = pair[1].ceil() as i32;
                if right > left {
                    target.fill_rect(Rect::new(left, y, right - left, 1), color);
                }
            }
        }
    }
}

fn paint_node<R: RenderTarget + ?Sized>(target: &mut R, node: &Node) {
    match &node.paint {
        Paint::Fill => target.fill_rect(node.bounds, node.color),
        Paint::RoundedRect { radii } => {
            shape::rounded_rect_corners(target, node.bounds, *radii, node.color)
        }
        Paint::Circle => shape::circle(target, node.bounds, node.color),
        Paint::Text { text, scale } => {
            text::draw_text(target, node.bounds, text, *scale, node.color)
        }
        Paint::Image { data } => paint_image(target, node.bounds, data),
    }
}

fn paint_image<R: RenderTarget + ?Sized>(target: &mut R, bounds: Rect, data: &ImageData) {
    if data.width == 0 || data.height == 0 || bounds.is_empty() {
        return;
    }
    let img_w = data.width as i64;
    let img_h = data.height as i64;
    let bw = bounds.width as i64;
    let bh = bounds.height as i64;
    for sy in 0..data.height {
        let y0 = bounds.y as i64 + (sy as i64 * bh) / img_h;
        let y1 = bounds.y as i64 + ((sy as i64 + 1) * bh) / img_h;
        if y1 <= y0 {
            continue;
        }
        for sx in 0..data.width {
            let color = data.pixels[(sy * data.width + sx) as usize];
            if color.a == 0 {
                continue;
            }
            let x0 = bounds.x as i64 + (sx as i64 * bw) / img_w;
            let x1 = bounds.x as i64 + ((sx as i64 + 1) * bw) / img_w;
            if x1 <= x0 {
                continue;
            }
            target.fill_rect(
                Rect::new(x0 as i32, y0 as i32, (x1 - x0) as i32, (y1 - y0) as i32),
                color,
            );
        }
    }
}

/// A target wrapper that clips clears and fills to one damage rectangle.
struct ClippedTarget<'a, R: RenderTarget + ?Sized> {
    inner: &'a mut R,
    clip: Rect,
    radii: Option<[i32; 4]>,
}

impl<R: RenderTarget + ?Sized> RenderTarget for ClippedTarget<'_, R> {
    fn clear(&mut self, color: Color) {
        self.inner.clear_rect(self.clip, color);
    }

    fn clear_rect(&mut self, rect: Rect, color: Color) {
        let clipped = rect.intersect(self.clip);
        if !clipped.is_empty() {
            self.inner.clear_rect(clipped, color);
        }
    }

    fn fill_rect(&mut self, rect: Rect, color: Color) {
        let clipped = rect.intersect(self.clip);
        if clipped.is_empty() {
            return;
        }
        let Some(radii) = self.radii else {
            self.inner.fill_rect(clipped, color);
            return;
        };
        let max_radius = self.clip.width.min(self.clip.height) / 2;
        let clamped = [
            radii[0].clamp(0, max_radius),
            radii[1].clamp(0, max_radius),
            radii[2].clamp(0, max_radius),
            radii[3].clamp(0, max_radius),
        ];
        let top_band = clamped[0].max(clamped[1]);
        let bottom_band = clamped[2].max(clamped[3]);
        if clipped.y >= self.clip.y + top_band
            && clipped.bottom() <= self.clip.bottom() - bottom_band
        {
            self.inner.fill_rect(clipped, color);
            return;
        }
        for y in clipped.y..clipped.bottom() {
            let (left_inset, right_inset) =
                crate::shape::rounded_row_insets(self.clip, radii, y - self.clip.y);
            let x0 = clipped.x.max(self.clip.x + left_inset);
            let x1 = clipped.right().min(self.clip.right() - right_inset);
            if x1 > x0 {
                self.inner.fill_rect(Rect::new(x0, y, x1 - x0, 1), color);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pixel::FrameBuffer;

    fn rect(x: i32, y: i32, width: i32, height: i32) -> Rect {
        Rect::new(x, y, width, height)
    }

    #[test]
    fn insert_requests_one_frame_then_goes_idle() {
        let mut scene = Scene::new();
        let id = scene.insert(Node::fill(rect(2, 2, 4, 4), Color::RED));
        assert_eq!(id.index(), 0);
        assert!(scene.needs_frame());
        assert_eq!(scene.damage(), Some(rect(2, 2, 4, 4)));

        let mut target = FrameBuffer::new(10, 10);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(2, 2), Color::RED);
        assert_eq!(target.pixel(7, 7), Color::TRANSPARENT);
        assert!(!scene.needs_frame());
        assert_eq!(scene.damage(), None);
        assert!(!scene.render(&mut target), "a clean scene draws nothing");
    }

    #[test]
    fn take_damage_clears_the_frame_request() {
        let mut scene = Scene::new();
        scene.insert(Node::fill(rect(1, 1, 2, 2), Color::RED));
        assert_eq!(scene.take_damage(), Some(rect(1, 1, 2, 2)));
        assert!(!scene.needs_frame());
        assert_eq!(scene.take_damage(), None);
    }

    #[test]
    fn moving_a_node_damages_old_and_new_bounds() {
        let mut scene = Scene::new();
        let id = scene.insert(Node::fill(rect(10, 10, 20, 20), Color::RED));
        scene.take_damage();

        let moved = Node::fill(rect(40, 10, 20, 20), Color::RED);
        assert!(scene.replace(id, moved));
        assert_eq!(
            scene.damage(),
            Some(rect(10, 10, 50, 20)),
            "damage covers both old and new bounds"
        );

        let mut target = FrameBuffer::new(80, 40);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(12, 12), Color::TRANSPARENT);
        assert_eq!(target.pixel(42, 12), Color::RED);
    }

    #[test]
    fn hiding_and_removing_clear_the_old_pixels() {
        let mut scene = Scene::new();
        let id = scene.insert(Node::fill(rect(1, 1, 5, 5), Color::WHITE));
        let mut target = FrameBuffer::new(8, 8);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(2, 2), Color::WHITE);

        assert!(scene.set_visible(id, false));
        assert_eq!(scene.damage(), Some(rect(1, 1, 5, 5)));
        assert!(!scene.set_visible(id, false), "an unchanged visibility is idle");
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(2, 2), Color::TRANSPARENT);

        assert!(scene.set_visible(id, true));
        assert_eq!(scene.damage(), Some(rect(1, 1, 5, 5)));
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(2, 2), Color::WHITE);

        let removed = scene.remove(id).expect("node is live");
        assert_eq!(removed.color, Color::WHITE);
        assert_eq!(scene.damage(), Some(rect(1, 1, 5, 5)));
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(2, 2), Color::TRANSPARENT);
        assert_eq!(scene.nodes().count(), 0);
    }

    #[test]
    fn later_nodes_paint_on_top() {
        let mut scene = Scene::new();
        scene.insert(Node::fill(rect(0, 0, 6, 6), Color::RED));
        scene.insert(Node::fill(rect(2, 2, 2, 2), Color::WHITE));
        let mut target = FrameBuffer::new(6, 6);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(1, 1), Color::RED);
        assert_eq!(target.pixel(2, 2), Color::WHITE);
    }

    #[test]
    fn hidden_insert_does_not_request_a_frame() {
        let mut scene = Scene::new();
        let mut node = Node::fill(rect(0, 0, 4, 4), Color::RED);
        node.visible = false;
        scene.insert(node);
        assert!(!scene.needs_frame());
    }

    #[test]
    fn invalidate_requests_a_frame_without_changing_nodes() {
        let mut scene = Scene::new();
        let id = scene.insert(Node::fill(rect(0, 0, 4, 4), Color::RED));
        assert!(scene.render(&mut FrameBuffer::new(4, 4)));
        assert!(!scene.needs_frame());

        scene.invalidate(rect(1, 1, 2, 2));
        assert!(scene.needs_frame());
        assert_eq!(scene.damage(), Some(rect(1, 1, 2, 2)));
        assert_eq!(scene.node(id).unwrap().color, Color::RED);
    }

    #[test]
    fn paint_damage_clears_and_clips_to_only_the_damage_rectangle() {
        let mut scene = Scene::new();
        let mut target = FrameBuffer::new(10, 10);
        target.clear(Color::WHITE);
        scene.insert(Node::fill(rect(0, 0, 10, 10), Color::RED));
        scene.take_damage();

        scene.paint_damage(&mut target, rect(2, 2, 3, 3));
        assert_eq!(target.pixel(2, 2), Color::RED);
        assert_eq!(target.pixel(4, 4), Color::RED);
        assert_eq!(target.pixel(1, 1), Color::WHITE, "outside the damage stays");
        assert_eq!(target.pixel(5, 5), Color::WHITE, "and is not repainted");
    }

    #[test]
    fn paint_leaves_the_damage_state_for_the_caller() {
        let mut scene = Scene::new();
        scene.insert(Node::fill(rect(1, 1, 2, 2), Color::WHITE));
        let damage = scene.take_damage();
        assert_eq!(damage, Some(rect(1, 1, 2, 2)));
        assert!(!scene.needs_frame());

        let mut target = FrameBuffer::new(4, 4);
        scene.paint(&mut target);
        assert_eq!(target.pixel(1, 1), Color::WHITE);
        assert!(!scene.needs_frame(), "paint does not request another frame");
    }

    #[test]
    fn text_and_shapes_paint_through_the_scene() {
        let mut scene = Scene::new();
        scene.insert(Node::text(
            rect(0, 0, 12, 10),
            "A",
            Color::WHITE,
            1,
        ));
        scene.insert(Node::circle(rect(2, 2, 4, 4), Color::RED));
        let mut target = FrameBuffer::new(12, 10);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(4, 4), Color::RED);
        assert_eq!(target.pixel(0, 1), Color::WHITE);
    }

    #[test]
    fn hit_test_returns_the_topmost_visible_node() {
        let mut scene = Scene::new();
        let back = scene.insert(Node::fill(rect(0, 0, 10, 10), Color::RED));
        let front = scene.insert(Node::fill(rect(2, 2, 4, 4), Color::WHITE));
        assert_eq!(scene.hit_test(3, 3), Some(front));
        assert_eq!(scene.hit_test(8, 8), Some(back));
        assert_eq!(scene.hit_test(20, 20), None);
        scene.set_visible(front, false);
        assert_eq!(scene.hit_test(3, 3), Some(back));
    }

    #[test]
    fn clear_damages_removed_nodes_and_empties_the_scene() {
        let mut scene = Scene::new();
        scene.insert(Node::fill(rect(1, 1, 3, 3), Color::RED));
        scene.insert(Node::fill(rect(5, 5, 2, 2), Color::WHITE));
        scene.take_damage();
        scene.clear();
        assert_eq!(scene.damage(), Some(rect(1, 1, 6, 6)));
        assert_eq!(scene.nodes().count(), 0);
        assert_eq!(scene.hit_test(1, 1), None);
    }

    #[test]
    fn nodes_carry_action_metadata() {
        let node = Node::fill(rect(0, 0, 10, 10), Color::WHITE)
            .with_item_id("snooze")
            .with_action("clock.snooze");
        assert_eq!(node.item_id.as_deref(), Some("snooze"));
        assert_eq!(node.action.as_deref(), Some("clock.snooze"));
    }

    #[test]
    fn node_clip_limits_painting_and_hit_testing() {
        let mut scene = Scene::new();
        let back = scene.insert(Node::fill(rect(0, 0, 10, 10), Color::BLACK));
        let row = scene.insert(
            Node::fill(rect(2, 2, 8, 8), Color::WHITE)
                .with_item_id("row")
                .with_clip(rect(2, 2, 4, 4)),
        );
        let mut target = FrameBuffer::new(10, 10);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(3, 3), Color::WHITE, "inside the clip");
        assert_eq!(target.pixel(8, 8), Color::BLACK, "clipped outside");
        assert_eq!(scene.hit_test(3, 3), Some(row));
        assert_eq!(scene.hit_test(8, 8), Some(back));
    }

    #[test]
    fn image_paint_scales_pixels_into_bounds() {
        use crate::image::ImageData;
        let data = ImageData {
            width: 2,
            height: 1,
            pixels: vec![Color::RED, Color::rgba(0, 0, 255, 255)],
        };
        let mut scene = Scene::new();
        scene.insert(Node::image(rect(0, 0, 4, 2), data));
        let mut target = FrameBuffer::new(4, 2);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(0, 0), Color::RED);
        assert_eq!(target.pixel(1, 1), Color::RED);
        assert_eq!(target.pixel(2, 0), Color::rgba(0, 0, 255, 255));
        assert_eq!(target.pixel(3, 1), Color::rgba(0, 0, 255, 255));
    }

    #[test]
    fn rounded_clip_masks_an_image_corner() {
        use crate::image::ImageData;
        let data = ImageData {
            width: 4,
            height: 4,
            pixels: vec![Color::RED; 16],
        };
        let mut scene = Scene::new();
        scene.insert(Node::fill(rect(0, 0, 4, 4), Color::BLACK));
        scene.insert(
            Node::image(rect(0, 0, 4, 4), data)
                .with_clip(rect(0, 0, 4, 4))
                .with_clip_radii([2, 2, 2, 2]),
        );
        let mut target = FrameBuffer::new(4, 4);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(0, 0), Color::BLACK, "a rounded corner keeps the frame");
        assert_eq!(target.pixel(3, 0), Color::BLACK, "on both top corners");
        assert_eq!(target.pixel(1, 1), Color::RED, "the picture inside the curve shows");
        assert_eq!(target.pixel(2, 2), Color::RED, "and its centre");
    }

    #[test]
    fn a_transformed_node_paints_damages_and_hit_tests_in_its_mapped_place() {
        use crate::geometry::Affine2D;
        let mut scene = Scene::new();
        let id = scene.insert(
            Node::fill(rect(0, 0, 10, 10), Color::RED).with_transform(
                Affine2D::translate(5, 0).multiply(Affine2D::scale(500, 500)),
            ),
        );
        // translate(5,0) * scale(.5,.5): 0..10 -> 0..5 -> 5..10 in x, 0..5 in y.
        assert_eq!(scene.damage(), Some(rect(5, 0, 5, 5)));
        let mut target = FrameBuffer::new(20, 10);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(6, 2), Color::RED);
        assert_eq!(target.pixel(1, 2), Color::TRANSPARENT);
        assert_eq!(target.pixel(12, 2), Color::TRANSPARENT);
        assert_eq!(scene.hit_test(6, 2), Some(id));
        assert_eq!(scene.hit_test(2, 2), None);
    }

    #[test]
    fn a_rotated_node_maps_its_hit_test_and_paints_its_quad() {
        use crate::geometry::Affine2D;
        let mut scene = Scene::new();
        let id = scene.insert(
            Node::fill(rect(0, 0, 10, 2), Color::RED).with_transform(
                Affine2D::translate(5, 5).multiply(Affine2D::rotate(90000)),
            ),
        );
        // Rotated 90 degrees then translated: 0..10 x 0..2 -> 3..5 x 5..15.
        assert_eq!(scene.damage(), Some(rect(3, 5, 2, 10)));
        let mut target = FrameBuffer::new(20, 20);
        assert!(scene.render(&mut target));
        assert_eq!(target.pixel(4, 8), Color::RED);
        assert_eq!(target.pixel(8, 4), Color::TRANSPARENT);
        assert_eq!(scene.hit_test(4, 8), Some(id));
        assert_eq!(scene.hit_test(8, 4), None);
    }
}
