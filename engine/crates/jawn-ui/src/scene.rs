//! The retained scene: nodes in paint order, damage records and idle detection.
//!
//! A node is a filled rectangle for this first slice. Mutations record the
//! union of the bounds they touched; a frame is produced only when something
//! changed, and `render` leaves the target untouched when the scene is idle.
//! Later slices add trees/clips, textures, text and a wgpu backend without
//! changing the damage contract.

use crate::geometry::Rect;
use crate::pixel::Color;
use crate::renderer::RenderTarget;

/// A stable identity for one node in a scene.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct NodeId(u32);

impl NodeId {
    pub fn index(self) -> u32 {
        self.0
    }
}

/// One retained scene node. Later slices grow the paint kinds; the bounds and
/// visibility stay the damage-tracking contract.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Node {
    pub bounds: Rect,
    pub color: Color,
    pub visible: bool,
}

impl Node {
    pub fn fill(bounds: Rect, color: Color) -> Node {
        Node {
            bounds,
            color,
            visible: true,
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
            self.add_damage(node.bounds);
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
                    .and_then(|old| if old.visible { Some(old.bounds) } else { None }),
                if node.visible { Some(node.bounds) } else { None },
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
            node.bounds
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
            self.add_damage(removed.bounds);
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
        for (_, node) in self.nodes() {
            if node.visible {
                target.fill_rect(node.bounds, node.color);
            }
        }
    }

    /// Render one frame through any backend target if anything changed;
    /// returns false when idle.
    ///
    /// The CPU fallback repaints the whole target after a dirty event. The
    /// damage rectangle is the contract the GPU renderer will use to repaint
    /// only changed regions.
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
}
