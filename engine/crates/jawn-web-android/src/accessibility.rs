//! Android accessibility bridge for the `jawn-web` host (A8 parity, A9 tree).
//!
//! The engine already builds an accessibility tree (`jawn_web::accessibility`)
//! from the live DOM: roles, names, descriptions, values, states and focus.
//! On Android the app's `JawnAccessibilityService` (or the view's own
//! `AccessibilityNodeProvider`) wants a flat node list in screen coordinates,
//! and performs actions (click, set text, scroll, focus) against it. This
//! module is that translation: `snapshot` walks the engine tree and attaches
//! each node's laid-out border box (when layout placed one) plus a stable
//! accessibility id, and `perform_action` maps an Android action back onto the
//! DOM through the same `Page` event forwarding the rest of the host uses.

use std::fmt;

use jawn_web::{
    build_accessibility_tree, layout_element_boxes, AccessibilityNode, Dom, ElementBox, JsRuntime,
    NodeId, Page, Role, DOCUMENT,
};

/// Node id the bridge reports for the document root.
pub const DOCUMENT_ACCESSIBILITY_ID: i32 = 1;

/// The Android accessibility actions the bridge understands (`AccessibilityNodeInfo.AccessibilityAction`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AndroidAccessibilityAction {
    Click,
    /// `ACTION_SET_TEXT` (32): replace a text control's value.
    SetText,
    /// `ACTION_SCROLL_FORWARD` (4096).
    ScrollForward,
    /// `ACTION_SCROLL_BACKWARD` (8192).
    ScrollBackward,
    /// `ACTION_FOCUS` (1).
    Focus,
    /// `ACTION_CLEAR_FOCUS` (2).
    ClearFocus,
}

impl AndroidAccessibilityAction {
    /// Decode the Android `ACTION_*` integer constants.
    pub fn from_action(action: i32) -> Option<AndroidAccessibilityAction> {
        match action {
            1 => Some(AndroidAccessibilityAction::Focus),
            2 => Some(AndroidAccessibilityAction::ClearFocus),
            16 => Some(AndroidAccessibilityAction::Click),
            32 => Some(AndroidAccessibilityAction::SetText),
            4096 => Some(AndroidAccessibilityAction::ScrollForward),
            8192 => Some(AndroidAccessibilityAction::ScrollBackward),
            _ => None,
        }
    }

    /// The Android action constant name for diagnostics and logs.
    pub fn constant(&self) -> &'static str {
        match self {
            AndroidAccessibilityAction::Click => "ACTION_CLICK",
            AndroidAccessibilityAction::SetText => "ACTION_SET_TEXT",
            AndroidAccessibilityAction::ScrollForward => "ACTION_SCROLL_FORWARD",
            AndroidAccessibilityAction::ScrollBackward => "ACTION_SCROLL_BACKWARD",
            AndroidAccessibilityAction::Focus => "ACTION_FOCUS",
            AndroidAccessibilityAction::ClearFocus => "ACTION_CLEAR_FOCUS",
        }
    }
}

/// Screen-space bounds of one accessibility node (pixels, viewport-relative,
/// the coordinate space `AndroidPageHost` lays out and presents in).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AccessibilityBounds {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl AccessibilityBounds {
    pub fn width(&self) -> i32 {
        (self.right - self.left).max(0)
    }

    pub fn height(&self) -> i32 {
        (self.bottom - self.top).max(0)
    }

    pub fn is_empty(&self) -> bool {
        self.width() == 0 || self.height() == 0
    }

    fn from_box(element_box: &ElementBox) -> AccessibilityBounds {
        AccessibilityBounds {
            left: element_box.x,
            top: element_box.y,
            right: element_box.x + element_box.width,
            bottom: element_box.y + element_box.height,
        }
    }
}

/// One flat accessibility node as the Android view reports it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AndroidAccessibilityNode {
    /// The bridge's own id (document root is 1); parents reference this.
    pub id: i32,
    /// The parent's bridge id, or 0 for the root.
    pub parent: i32,
    /// The live DOM node, for the host's own event and action calls.
    pub node: Option<NodeId>,
    pub role: &'static str,
    pub name: String,
    pub description: String,
    pub value: Option<String>,
    pub level: Option<u8>,
    pub bounds: AccessibilityBounds,
    pub focusable: bool,
    pub focused: bool,
    pub disabled: bool,
    pub checkable: bool,
    pub checked: bool,
    pub clickable: bool,
    pub editable: bool,
    pub visible: bool,
    pub children: Vec<i32>,
}

/// The Android shape of one role (the class name an accessibility service logs
/// and matches on).
pub fn role_name(role: Role) -> &'static str {
    match role {
        Role::Document => "Document",
        Role::Banner => "Banner",
        Role::Navigation => "Navigation",
        Role::Main => "Main",
        Role::ContentInfo => "ContentInfo",
        Role::Region => "Region",
        Role::Form => "Form",
        Role::Heading => "Heading",
        Role::Link => "Link",
        Role::Button => "Button",
        Role::TextBox => "TextBox",
        Role::SearchBox => "SearchBox",
        Role::CheckBox => "CheckBox",
        Role::RadioButton => "RadioButton",
        Role::ComboBox => "ComboBox",
        Role::ListBox => "ListBox",
        Role::List => "List",
        Role::ListItem => "ListItem",
        Role::Option => "Option",
        Role::Image => "Image",
        Role::Paragraph => "Paragraph",
        Role::Table => "Table",
        Role::Row => "Row",
        Role::Cell => "Cell",
        Role::ColumnHeader => "ColumnHeader",
        Role::RowHeader => "RowHeader",
        Role::Group => "Group",
        Role::Separator => "Separator",
        Role::Dialog => "Dialog",
        Role::Slider => "Slider",
        Role::ProgressBar => "ProgressBar",
        Role::Switch => "Switch",
        Role::Tab => "Tab",
        Role::TabPanel => "TabPanel",
        Role::TabList => "TabList",
        Role::Toolbar => "Toolbar",
        Role::MenuItem => "MenuItem",
        Role::Menu => "Menu",
        Role::MenuBar => "MenuBar",
        Role::Alert => "Alert",
        Role::Status => "Status",
        Role::Note => "Note",
        Role::Article => "Article",
        Role::Complementary => "Complementary",
        Role::Search => "Search",
        Role::Tooltip => "Tooltip",
        Role::Tree => "Tree",
        Role::TreeItem => "TreeItem",
        Role::RowGroup => "RowGroup",
        Role::Generic => "Generic",
        Role::Text => "Text",
    }
}

fn is_checkable(role: Role) -> bool {
    matches!(role, Role::CheckBox | Role::RadioButton | Role::Switch)
}

fn is_clickable(role: Role) -> bool {
    matches!(
        role,
        Role::Button
            | Role::Link
            | Role::MenuItem
            | Role::Tab
            | Role::Option
            | Role::TreeItem
            | Role::CheckBox
            | Role::RadioButton
            | Role::Switch
    )
}

fn is_editable(role: Role) -> bool {
    matches!(role, Role::TextBox | Role::SearchBox)
}

/// Map a DOM node to its element-index path (`ElementBox::path`), or `None`
/// for a text/comment node (which layout's element boxes never name).
pub fn element_path(dom: &Dom, node: NodeId) -> Option<Vec<usize>> {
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

fn boxes_for(page: &Page) -> Vec<ElementBox> {
    let (width, height) = page.viewport();
    layout_element_boxes(&page.document(), &page.stylesheet, width, height)
}

fn bounds_for(dom: &Dom, boxes: &[ElementBox], node: NodeId) -> AccessibilityBounds {
    let Some(path) = element_path(dom, node) else {
        return AccessibilityBounds {
            left: 0,
            top: 0,
            right: 0,
            bottom: 0,
        };
    };
    let Some(element_box) = boxes
        .iter()
        .find(|element_box| element_box.path == path)
    else {
        return AccessibilityBounds {
            left: 0,
            top: 0,
            right: 0,
            bottom: 0,
        };
    };
    if element_box.width <= 0 || element_box.height <= 0 {
        return AccessibilityBounds {
            left: 0,
            top: 0,
            right: 0,
            bottom: 0,
        };
    }
    AccessibilityBounds::from_box(element_box)
}

/// The flat Android accessibility tree for `page`: parent before child, every
/// node with its role, name, states and laid-out bounds.
pub fn snapshot(page: &Page) -> Vec<AndroidAccessibilityNode> {
    let tree = build_accessibility_tree(&page.dom);
    let boxes = boxes_for(page);
    let mut out = Vec::new();
    let mut next_id = DOCUMENT_ACCESSIBILITY_ID;
    push_android_node(page, &tree, 0, &boxes, &mut next_id, &mut out);
    out
}

fn push_android_node(
    page: &Page,
    node: &AccessibilityNode,
    parent: i32,
    boxes: &[ElementBox],
    next_id: &mut i32,
    out: &mut Vec<AndroidAccessibilityNode>,
) {
    let id = *next_id;
    *next_id += 1;
    let bounds = node
        .node
        .map(|dom_node| bounds_for(&page.dom, boxes, dom_node))
        .unwrap_or(AccessibilityBounds {
            left: 0,
            top: 0,
            right: 0,
            bottom: 0,
        });
    // Visible means the node has a laid-out box, is a text node inside one,
    // or is the document/synthetic root; hidden subtrees were already dropped
    // by the engine tree.
    let visible = node.node.is_none()
        || node.node == Some(DOCUMENT)
        || !bounds.is_empty()
        || node
            .node
            .map(|dom_node| matches!(page.dom.kind(dom_node), Some(jawn_web::NodeKind::Text(_))))
            .unwrap_or(false);
    out.push(AndroidAccessibilityNode {
        id,
        parent,
        node: node.node,
        role: role_name(node.role),
        name: node.name.clone(),
        description: node.description.clone(),
        value: node.value.clone(),
        level: node.level,
        bounds,
        focusable: node.focusable,
        focused: node.focused,
        disabled: node.disabled,
        checkable: is_checkable(node.role),
        checked: node.checked.unwrap_or(false),
        clickable: is_clickable(node.role) && !node.disabled,
        editable: is_editable(node.role) && !node.disabled && !node.readonly,
        visible,
        children: Vec::new(),
    });
    let mut children = Vec::new();
    for child in &node.children {
        let child_id = *next_id;
        push_android_node(page, child, id, boxes, next_id, out);
        children.push(child_id);
    }
    if let Some(entry) = out.iter_mut().find(|entry| entry.id == id) {
        entry.children = children;
    }
}

/// Why an Android accessibility action did nothing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AccessibilityActionError {
    UnknownNode(i32),
    UnknownAction(i32),
    Disabled,
    NotEditable,
    NotFocusable,
    NotScrollable,
}

impl fmt::Display for AccessibilityActionError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            AccessibilityActionError::UnknownNode(id) => {
                write!(f, "no accessibility node {id}")
            }
            AccessibilityActionError::UnknownAction(action) => {
                write!(f, "unknown Android accessibility action {action}")
            }
            AccessibilityActionError::Disabled => write!(f, "the accessibility node is disabled"),
            AccessibilityActionError::NotEditable => {
                write!(f, "the accessibility node does not accept text")
            }
            AccessibilityActionError::NotFocusable => {
                write!(f, "the accessibility node cannot take focus")
            }
            AccessibilityActionError::NotScrollable => {
                write!(f, "the accessibility node is not a scroll container")
            }
        }
    }
}

impl std::error::Error for AccessibilityActionError {}

/// A scroll step: one viewport of the container (or `delta` pixels when given).
pub const SCROLL_STEP_PX: i32 = 64;

/// What one action changed on the page.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AccessibilityActionOutcome {
    pub node: NodeId,
    pub action: &'static str,
    pub handled: bool,
    /// The node's new value after `SetText`.
    pub value: Option<String>,
    /// The node's new scroll offset `(left, top)` after a scroll action.
    pub scroll: Option<(i32, i32)>,
}

/// Perform one Android accessibility action on the node with bridge id
/// `accessibility_id`, forwarding events to `runtime`.
pub fn perform_action(
    page: &mut Page,
    runtime: &mut dyn JsRuntime,
    accessibility_id: i32,
    action: i32,
    text: Option<&str>,
    scroll_delta: Option<i32>,
) -> Result<AccessibilityActionOutcome, AccessibilityActionError> {
    let android_action = AndroidAccessibilityAction::from_action(action)
        .ok_or(AccessibilityActionError::UnknownAction(action))?;
    let snapshot_nodes = snapshot(page);
    let target = snapshot_nodes
        .iter()
        .find(|entry| entry.id == accessibility_id)
        .ok_or(AccessibilityActionError::UnknownNode(accessibility_id))?;
    let node = target
        .node
        .ok_or(AccessibilityActionError::UnknownNode(accessibility_id))?;
    if target.disabled && !matches!(android_action, AndroidAccessibilityAction::ClearFocus) {
        return Err(AccessibilityActionError::Disabled);
    }
    match android_action {
        AndroidAccessibilityAction::Click => {
            let event = page.forward_dom_events_to_js(runtime, |dom| dom.click(node));
            Ok(AccessibilityActionOutcome {
                node,
                action: android_action.constant(),
                handled: !event.default_prevented,
                value: page.dom.value(node),
                scroll: None,
            })
        }
        AndroidAccessibilityAction::SetText => {
            if !page.dom.is_text_editable(node) {
                return Err(AccessibilityActionError::NotEditable);
            }
            let wanted = text.unwrap_or("");
            let changed = page.forward_dom_events_to_js(runtime, |dom| {
                dom.edit_value(node, wanted)
            });
            Ok(AccessibilityActionOutcome {
                node,
                action: android_action.constant(),
                handled: changed || page.dom.value(node).as_deref() == Some(wanted),
                value: page.dom.value(node),
                scroll: None,
            })
        }
        AndroidAccessibilityAction::Focus => {
            if !target.focusable {
                return Err(AccessibilityActionError::NotFocusable);
            }
            let focused = page.forward_dom_events_to_js(runtime, |dom| dom.focus(node));
            Ok(AccessibilityActionOutcome {
                node,
                action: android_action.constant(),
                handled: focused,
                value: page.dom.value(node),
                scroll: None,
            })
        }
        AndroidAccessibilityAction::ClearFocus => {
            let cleared = page.forward_dom_events_to_js(runtime, |dom| dom.blur());
            Ok(AccessibilityActionOutcome {
                node,
                action: android_action.constant(),
                handled: cleared,
                value: page.dom.value(node),
                scroll: None,
            })
        }
        AndroidAccessibilityAction::ScrollForward | AndroidAccessibilityAction::ScrollBackward => {
            let boxes = boxes_for(page);
            let extent = element_path(&page.dom, node)
                .and_then(|path| boxes.into_iter().find(|element_box| element_box.path == path))
                .ok_or(AccessibilityActionError::NotScrollable)?;
            let step = scroll_delta.unwrap_or(SCROLL_STEP_PX).max(1);
            let (left, top) = page.dom.scroll_offset(node);
            let horizontal = extent.scroll_width > extent.width;
            let vertical = extent.scroll_height > extent.height;
            if !horizontal && !vertical {
                return Err(AccessibilityActionError::NotScrollable);
            }
            let forward = android_action == AndroidAccessibilityAction::ScrollForward;
            // Prefer the axis that actually overflows: vertical first, the way
            // Android scrolls a list.
            let (next_left, next_top) = if vertical {
                (
                    left,
                    if forward {
                        top.saturating_add(step)
                    } else {
                        top.saturating_sub(step)
                    },
                )
            } else {
                (
                    if forward {
                        left.saturating_add(step)
                    } else {
                        left.saturating_sub(step)
                    },
                    top,
                )
            };
            let clamped =
                page.forward_dom_events_to_js(runtime, |dom| {
                    dom.set_scroll_offset(node, next_left, next_top)
                });
            let max_top = (extent.scroll_height - extent.height).max(0);
            let max_left = (extent.scroll_width - extent.width).max(0);
            let clamped = (clamped.0.clamp(0, max_left), clamped.1.clamp(0, max_top));
            let handled = clamped != (left, top);
            Ok(AccessibilityActionOutcome {
                node,
                action: android_action.constant(),
                handled,
                value: page.dom.value(node),
                scroll: Some(clamped),
            })
        }
    }
}
