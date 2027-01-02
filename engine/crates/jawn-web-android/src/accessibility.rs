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
    /// The Android widget class (`android.widget.*`) for `AccessibilityNodeInfo.setClassName`.
    pub android_class: &'static str,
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
    pub selected: bool,
    /// `aria-expanded` (`Some` when the node is expandable).
    pub expanded: Option<bool>,
    /// `aria-busy` on live regions.
    pub busy: bool,
    /// `aria-live` level ("polite"/"assertive") when set.
    pub live: Option<String>,
    pub clickable: bool,
    pub editable: bool,
    /// The node is a scroll container (Android `setScrollable` + scroll actions).
    pub scrollable: bool,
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

/// Whether the laid-out element for `node` scrolls on either axis; the Kotlin
/// provider reports this as `setScrollable(true)` and adds scroll actions.
fn scrollable_for(dom: &Dom, boxes: &[ElementBox], node: NodeId) -> bool {
    let Some(path) = element_path(dom, node) else {
        return false;
    };
    boxes
        .iter()
        .find(|element_box| element_box.path == path)
        .map(|element_box| {
            element_box.scroll_width > element_box.width
                || element_box.scroll_height > element_box.height
        })
        .unwrap_or(false)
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
    let scrollable = node
        .node
        .map(|dom_node| scrollable_for(&page.dom, boxes, dom_node))
        .unwrap_or(false);
    out.push(AndroidAccessibilityNode {
        id,
        parent,
        node: node.node,
        role: role_name(node.role),
        android_class: node.role.android_class_name(),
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
        selected: node.selected.unwrap_or(false),
        expanded: node.expanded,
        busy: node.busy,
        live: node.live.clone(),
        clickable: is_clickable(node.role) && !node.disabled,
        editable: is_editable(node.role) && !node.disabled && !node.readonly,
        scrollable,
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

/// Escape a string for a JSON string body (quotes, backslashes and controls).
fn json_escape(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 2);
    for ch in input.chars() {
        match ch {
            '"' => out.push_str("\\\"") ,
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

/// Serialize one flat Android node as a JSON object. `children` are bridge
/// ids; the Kotlin `AccessibilityNodeProvider` builds virtual nodes from it.
pub fn node_json(node: &AndroidAccessibilityNode) -> String {
    let children = node
        .children
        .iter()
        .map(|id| id.to_string())
        .collect::<Vec<_>>()
        .join(",");
    let level = match node.level {
        Some(level) => level.to_string(),
        None => "null".to_string(),
    };
    let value = node.value.as_deref().map(json_escape).unwrap_or_default();
    let live = node.live.as_deref().map(json_escape).unwrap_or_default();
    format!(
        "{{\"id\":{},\"parent\":{},\"role\":\"{}\",\"class\":\"{}\",\"name\":\"{}\",\"description\":\"{}\",\"value\":\"{}\",\"level\":{},\"left\":{},\"top\":{},\"right\":{},\"bottom\":{},\"focusable\":{},\"focused\":{},\"disabled\":{},\"checkable\":{},\"checked\":{},\"selected\":{},\"expandable\":{},\"expanded\":{},\"busy\":{},\"live\":\"{}\",\"clickable\":{},\"editable\":{},\"scrollable\":{},\"visible\":{},\"children\":[{}]}}",
        node.id,
        node.parent,
        json_escape(node.role),
        json_escape(node.android_class),
        json_escape(&node.name),
        json_escape(&node.description),
        value,
        level,
        node.bounds.left,
        node.bounds.top,
        node.bounds.right,
        node.bounds.bottom,
        node.focusable,
        node.focused,
        node.disabled,
        node.checkable,
        node.checked,
        node.selected,
        node.expanded.is_some(),
        node.expanded.unwrap_or(false),
        node.busy,
        live,
        node.clickable,
        node.editable,
        node.scrollable,
        node.visible,
        children
    )
}

/// Serialize the flat node list the host FFI returns to the Android shell.
pub fn snapshot_json(nodes: &[AndroidAccessibilityNode]) -> String {
    let mut out = String::from("[");
    for (index, node) in nodes.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&node_json(node));
    }
    out.push(']');
    out
}

/// Render the flat bridge tree as a uiautomator-style dump: one indented line
/// per node with its Android class, bridge id, text/description/value, state
/// flags and laid-out bounds. The A9.2 harness and the Android preload runner
/// print this record so a dump can be compared across host and phone
/// (job 00000325).
///
pub fn dump_text(nodes: &[AndroidAccessibilityNode]) -> String {
    let mut out = String::new();
    for node in nodes {
        let mut depth = 0usize;
        let mut parent = node.parent;
        while parent != 0 && depth < 64 {
            match nodes.iter().find(|entry| entry.id == parent) {
                Some(entry) => {
                    depth += 1;
                    parent = entry.parent;
                }
                None => break,
            }
        }
        for _ in 0..depth {
            out.push_str("  ");
        }
        out.push_str(node.android_class);
        out.push_str(&format!(" id={}", node.id));
        if !node.name.is_empty() {
            out.push_str(&format!(" text=\"{}\"", node.name.replace('"', "\\\"")));
        }
        if !node.description.is_empty() {
            out.push_str(&format!(" desc=\"{}\"", node.description.replace('"', "\\\"")));
        }
        if let Some(value) = &node.value {
            if !value.is_empty() {
                out.push_str(&format!(" value=\"{}\"", value.replace('"', "\\\"")));
            }
        }
        let mut states = Vec::new();
        if node.focusable {
            states.push(if node.focused { "focused" } else { "focusable" });
        }
        if node.clickable {
            states.push("clickable");
        }
        if node.editable {
            states.push("editable");
        }
        if node.checkable {
            states.push(if node.checked { "checked" } else { "unchecked" });
        }
        if node.scrollable {
            states.push("scrollable");
        }
        if node.disabled {
            states.push("disabled");
        }
        if !node.visible {
            states.push("hidden");
        }
        if !states.is_empty() {
            out.push_str(" [");
            out.push_str(&states.join(" "));
            out.push(']');
        }
        out.push_str(&format!(
            " bounds={},{}-{},{}",
            node.bounds.left, node.bounds.top, node.bounds.right, node.bounds.bottom
        ));
        out.push('\n');
    }
    out
}

#[cfg(test)]
mod android_a11y_contract_tests {
    use super::*;

    fn shop_page() -> Page {
        Page::parse(
            "<html><head><title>Shop</title></head><body><h1>Shop</h1>\
             <label for=q>Search</label>\
             <input id=q type=search placeholder=Find required value=cats>\
             <button id=go>Go</button>\
             <input type=checkbox checked>\
             </body></html>",
        )
    }

    #[test]
    fn snapshot_json_carries_android_provider_contract() {
        let page = shop_page();
        let nodes = snapshot(&page);
        assert!(nodes.len() > 3, "expected a tree, got {}", nodes.len());
        let json = snapshot_json(&nodes);
        assert!(json.contains("\"class\":\"android.widget.EditText\""), "json={json}");
        assert!(json.contains("\"class\":\"android.widget.Button\""), "json={json}");
        assert!(json.contains("\"value\":"), "json={json}");
        assert!(json.contains("\"description\":"), "json={json}");
        assert!(json.contains("\"level\":1"), "json={json}");
        assert!(json.contains("\"children\":["), "json={json}");
        assert!(json.contains("\"scrollable\":false"), "json={json}");
        assert!(json.contains("\"selected\":"), "json={json}");
        assert!(json.contains("\"expandable\":"), "json={json}");
        assert!(json.contains("\"expanded\":"), "json={json}");
        assert!(json.contains("\"busy\":"), "json={json}");
        assert!(json.contains("\"live\":\""), "json={json}");
        assert!(json.starts_with('[') && json.ends_with(']'));
        assert_eq!(json.matches("\"id\":").count(), nodes.len());
        assert_eq!(json.matches("\"class\":").count(), nodes.len());
    }

    #[test]
    fn snapshot_json_carries_selected_expanded_busy_and_live() {
        let page = Page::parse(
            "<html><body><div role=\"tab\" aria-selected=\"true\">One</div>\
             <button aria-expanded=\"false\">Menu</button>\
             <div role=\"status\" aria-live=\"polite\" aria-busy=\"true\">Saving</div>\
             </body></html>",
        );
        let nodes = snapshot(&page);
        let json = snapshot_json(&nodes);
        assert!(json.contains("\"selected\":true"), "json={json}");
        assert!(json.contains("\"expandable\":true,\"expanded\":false"), "json={json}");
        assert!(json.contains("\"busy\":true"), "json={json}");
        assert!(json.contains("\"live\":\"polite\""), "json={json}");
        let menu = nodes.iter().find(|node| node.name == "Menu").expect("menu node");
        assert_eq!(menu.expanded, Some(false));
        let status = nodes.iter().find(|node| node.role == "Status").expect("status node");
        assert!(status.busy);
        assert_eq!(status.live.as_deref(), Some("polite"));
    }

    #[test]
    fn action_constants_decode_and_name() {
        assert_eq!(AndroidAccessibilityAction::from_action(16), Some(AndroidAccessibilityAction::Click));
        assert_eq!(AndroidAccessibilityAction::from_action(32), Some(AndroidAccessibilityAction::SetText));
        assert_eq!(AndroidAccessibilityAction::from_action(4096), Some(AndroidAccessibilityAction::ScrollForward));
        assert_eq!(AndroidAccessibilityAction::from_action(1), Some(AndroidAccessibilityAction::Focus));
        assert_eq!(AndroidAccessibilityAction::from_action(999_999), None);
        assert_eq!(AndroidAccessibilityAction::Click.constant(), "ACTION_CLICK");
    }

    #[test]
    fn json_escape_handles_quotes_newlines() {
        assert_eq!(json_escape("x\ny"), "x\\ny");
        assert_eq!(json_escape("a\"b"), "a\\\"b");
    }

    #[test]
    fn dump_text_lists_classes_states_and_bounds() {
        let page = shop_page();
        let nodes = snapshot(&page);
        let dump = dump_text(&nodes);
        assert!(dump.contains("android.widget.Button"), "{dump}");
        assert!(dump.contains("id=1"), "{dump}");
        assert!(dump.contains("text=\"Shop\""), "{dump}");
        assert!(dump.contains("clickable") || dump.contains("focusable"), "{dump}");
        assert!(dump.contains("bounds="), "{dump}");
        assert_eq!(dump.lines().count(), nodes.len(), "{dump}");
    }
}
