//! Accessibility tree for `jawn-web` (A9): roles, accessible names, states and
//! children derived from the live DOM.
//!
//! The tree is a plain Rust structure the host shells (AT-SPI on Linux, the
//! Android accessibility bridge) can walk. Roles come from an explicit `role`
//! attribute or the element's tag; names follow the ARIA order
//! (`aria-labelledby`, `aria-label`, `<label>`, `alt`/`value`, contents,
//! `placeholder`, `title`); states mirror live form/focus state. Hidden
//! subtrees (`hidden`, `aria-hidden="true"`, inline `display:none`/
//! `visibility:hidden`, non-rendered tags) are omitted, and
//! `role="presentation"`/`"none"` nodes are unwrapped into their children.

use jawn_web_dom::dom::{Dom, NodeId, NodeKind, DOCUMENT};

/// One accessibility role (a pragmatic subset of ARIA).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Role {
    Document,
    Banner,
    Navigation,
    Main,
    ContentInfo,
    Region,
    Form,
    Heading,
    Link,
    Button,
    TextBox,
    SearchBox,
    CheckBox,
    RadioButton,
    ComboBox,
    ListBox,
    List,
    ListItem,
    Option,
    Image,
    Paragraph,
    Table,
    Row,
    Cell,
    ColumnHeader,
    Group,
    Separator,
    Dialog,
    Slider,
    ProgressBar,
    Switch,
    RowHeader,
    Tab,
    TabPanel,
    Toolbar,
    MenuItem,
    Alert,
    Status,
    Note,
    Article,
    Complementary,
    Search,
    TabList,
    Menu,
    MenuBar,
    Tooltip,
    Tree,
    TreeItem,
    RowGroup,
    Generic,
    Text,
}

/// One node of the accessibility tree.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AccessibilityNode {
    /// The DOM node this came from (`None` only for a synthetic root).
    pub node: Option<NodeId>,
    pub role: Role,
    pub name: String,
    pub description: String,
    /// Heading level (1–6) for `Heading`, else `None`.
    pub level: Option<u8>,
    /// Current control value for text boxes, selects and options.
    pub value: Option<String>,
    /// Checked state for checkboxes and radio buttons.
    pub checked: Option<bool>,
    /// Selected state for options.
    pub selected: Option<bool>,
    /// `aria-expanded` state.
    pub expanded: Option<bool>,
    /// `aria-pressed` on toggle buttons (`None` when mixed or absent).
    pub pressed: Option<bool>,
    /// `aria-invalid` (`Some(true)` for `true`/`grammar`/`spelling`, `Some(false)` for `false`).
    pub invalid: Option<bool>,
    /// `aria-current` value (`page`, `step`, ...; `None` when false or absent).
    pub current: Option<String>,
    /// `aria-live` (`polite` or `assertive`; `None` otherwise).
    pub live: Option<String>,
    /// `aria-multiselectable` on lists and listboxes.
    pub multiselectable: bool,
    /// `aria-busy` (a live region is still updating).
    pub busy: bool,
    /// `aria-haspopup` (the control opens a popup).
    pub haspopup: bool,
    pub disabled: bool,
    pub required: bool,
    pub readonly: bool,
    pub focused: bool,
    /// Whether keyboard focus can land on this node (DOM focusable, visible).
    pub focusable: bool,
    /// The element's `tabindex` (0 when unset); negative values stay out of
    /// the sequential tab order.
    pub tab_index: i32,
    pub children: Vec<AccessibilityNode>,
}

impl AccessibilityNode {
    /// Every node in tree order, including `self`.
    pub fn flatten(&self) -> Vec<&AccessibilityNode> {
        let mut out = Vec::new();
        self.collect(&mut out);
        out
    }

    fn collect<'a>(&'a self, out: &mut Vec<&'a AccessibilityNode>) {
        out.push(self);
        for child in &self.children {
            child.collect(out);
        }
    }

    /// The first node (in tree order) with `role`.
    pub fn find_role(&self, role: Role) -> Option<&AccessibilityNode> {
        if self.role == role {
            return Some(self);
        }
        for child in &self.children {
            if let Some(found) = child.find_role(role) {
                return Some(found);
            }
        }
        None
    }

    /// Keyboard-focusable nodes in accessibility tree order (the tab
    /// sequence minus hidden and disabled nodes).
    pub fn focusable_nodes(&self) -> Vec<&AccessibilityNode> {
        let mut nodes: Vec<(usize, &AccessibilityNode)> = self
            .flatten()
            .into_iter()
            .filter(|node| node.focusable && node.tab_index >= 0)
            .enumerate()
            .collect();
        nodes.sort_by_key(|(order, node)| {
            (
                if node.tab_index > 0 { 0 } else { 1 },
                node.tab_index.max(0),
                *order,
            )
        });
        nodes.into_iter().map(|(_, node)| node).collect()
    }

    /// The next (or previous) focusable node from `current`, wrapping around;
    /// with no current focus this starts at the first (or last) focusable.
    pub fn next_focusable(&self, current: Option<NodeId>, forward: bool) -> Option<&AccessibilityNode> {
        let nodes = self.focusable_nodes();
        if nodes.is_empty() {
            return None;
        }
        let position = current.and_then(|id| nodes.iter().position(|node| node.node == Some(id)));
        let index = match (position, forward) {
            (Some(position), true) => (position + 1) % nodes.len(),
            (Some(position), false) => (position + nodes.len() - 1) % nodes.len(),
            (None, true) => 0,
            (None, false) => nodes.len() - 1,
        };
        nodes.get(index).copied()
    }

    /// The accessibility node that currently has DOM focus, if any.
    pub fn focused_node(&self) -> Option<&AccessibilityNode> {
        self.flatten().into_iter().find(|node| node.focused)
    }
}

/// Build the accessibility tree for `dom`.
pub fn build_accessibility_tree(dom: &Dom) -> AccessibilityNode {
    let focused = dom.active_element();
    let mut children = Vec::new();
    for child in dom.element_children(DOCUMENT) {
        push_node(dom, child, focused, &mut children);
    }
    AccessibilityNode {
        node: Some(DOCUMENT),
        role: Role::Document,
        name: document_title(dom).unwrap_or_default(),
        description: String::new(),
        level: None,
        value: None,
        checked: None,
        selected: None,
        expanded: None,
        pressed: None,
        invalid: None,
        current: None,
        live: None,
        multiselectable: false,
        busy: false,
        haspopup: false,
        disabled: false,
        required: false,
        readonly: false,
        focused: false,
        focusable: false,
        tab_index: 0,
        children,
    }
}

/// Move DOM focus to an accessibility node; false when it is not a visible
/// focusable node (disabled, hidden or absent from the accessibility tree).
pub fn focus_accessibility_node(dom: &mut Dom, node: NodeId) -> bool {
    let reachable = build_accessibility_tree(dom)
        .flatten()
        .into_iter()
        .any(|accessible| accessible.node == Some(node) && accessible.focusable);
    reachable && dom.focus(node)
}

/// Run a node's default activation (click) action; false when the node is
/// absent, disabled or its click was cancelled with `preventDefault()`.
pub fn activate_accessibility_node(dom: &mut Dom, node: NodeId) -> bool {
    let allowed = build_accessibility_tree(dom)
        .flatten()
        .into_iter()
        .find(|accessible| accessible.node == Some(node))
        .map(|accessible| !accessible.disabled)
        .unwrap_or(false);
    if !allowed {
        return false;
    }
    let event = dom.click(node);
    !event.default_prevented
}

fn push_node(
    dom: &Dom,
    id: NodeId,
    focused: Option<NodeId>,
    out: &mut Vec<AccessibilityNode>,
) {
    match dom.kind(id) {
        Some(NodeKind::Text(text)) => {
            let name = collapse_whitespace(text);
            if !name.is_empty() {
                out.push(AccessibilityNode {
                    node: Some(id),
                    role: Role::Text,
                    name,
                    description: String::new(),
                    level: None,
                    value: None,
                    checked: None,
                    selected: None,
                    expanded: None,
                    pressed: None,
                    invalid: None,
                    current: None,
                    live: None,
                    multiselectable: false,
                    busy: false,
                    haspopup: false,
                    disabled: false,
                    required: false,
                    readonly: false,
                    focused: false,
                    focusable: false,
                    tab_index: 0,
                    children: Vec::new(),
                });
            }
            return;
        }
        Some(NodeKind::Element(_)) => {}
        _ => return,
    }
    if is_hidden(dom, id) {
        return;
    }
    let role_attr = dom
        .attr(id, "role")
        .map(|role| role.trim().to_ascii_lowercase());
    if matches!(role_attr.as_deref(), Some("presentation") | Some("none")) {
        for &child in dom.children(id) {
            push_node(dom, child, focused, out);
        }
        return;
    }
    let role = element_role(dom, id);
    let name = accessible_name(dom, id, role);
    let description = described_by_text(dom, id)
        .or_else(|| dom.attr(id, "aria-description").map(collapse_whitespace))
        .or_else(|| dom.attr(id, "title").map(collapse_whitespace))
        .unwrap_or_default();
    let mut children = Vec::new();
    for &child in dom.children(id) {
        push_node(dom, child, focused, &mut children);
    }
    // Named content roles carry their text as the name, not as extra text
    // children.
    if matches!(
        role,
        Role::Heading
            | Role::Link
            | Role::Button
            | Role::ListItem
            | Role::Option
            | Role::Cell
            | Role::ColumnHeader
            | Role::RowHeader
            | Role::Switch
            | Role::Tab
            | Role::MenuItem
            | Role::TreeItem
    ) {
        children.retain(|child| child.role != Role::Text);
    }
    let value = if matches!(role, Role::Slider | Role::ProgressBar) {
        dom.attr(id, "aria-valuenow")
            .map(|text| text.trim().to_string())
            .or_else(|| dom.attr(id, "value").map(|text| text.trim().to_string()))
            .filter(|text| !text.is_empty())
            .or_else(|| dom.value(id))
    } else if matches!(
        role,
        Role::TextBox | Role::SearchBox | Role::ComboBox | Role::ListBox | Role::Option
    ) {
        dom.value(id)
    } else {
        None
    };
    let checked = if matches!(role, Role::CheckBox | Role::RadioButton | Role::Switch) {
        dom.attr(id, "aria-checked")
            .and_then(parse_bool_attr)
            .or(Some(dom.checked(id)))
    } else if role == Role::Option {
        dom.attr(id, "aria-checked").and_then(parse_bool_attr)
    } else {
        None
    };
    let selected = if role == Role::Option {
        Some(option_selected(dom, id))
    } else if matches!(role, Role::Tab | Role::Row | Role::Cell | Role::TreeItem) {
        dom.attr(id, "aria-selected").and_then(parse_bool_attr)
    } else {
        None
    };
    let expanded = dom.attr(id, "aria-expanded").and_then(parse_bool_attr);
    let pressed = dom.attr(id, "aria-pressed").and_then(parse_bool_attr);
    let invalid = dom.attr(id, "aria-invalid").and_then(|value| {
        let lower = value.trim().to_ascii_lowercase();
        if lower == "false" {
            Some(false)
        } else if matches!(lower.as_str(), "true" | "grammar" | "spelling") {
            Some(true)
        } else {
            None
        }
    });
    let current = dom.attr(id, "aria-current").and_then(|value| {
        let lower = value.trim().to_ascii_lowercase();
        if lower.is_empty() || lower == "false" {
            None
        } else {
            Some(lower)
        }
    });
    let live = dom
        .attr(id, "aria-live")
        .and_then(|value| {
            let lower = value.trim().to_ascii_lowercase();
            if lower == "polite" || lower == "assertive" {
                Some(lower)
            } else {
                None
            }
        })
        .or_else(|| match role {
            Role::Alert => Some("assertive".to_string()),
            Role::Status => Some("polite".to_string()),
            _ => None,
        });
    let multiselectable = bool_attr(dom, id, "aria-multiselectable");
    let busy = bool_attr(dom, id, "aria-busy");
    let haspopup = dom
        .attr(id, "aria-haspopup")
        .map(|value| {
            let lower = value.trim().to_ascii_lowercase();
            !lower.is_empty() && lower != "false"
        })
        .unwrap_or(false);
    let disabled = dom.is_disabled(id) || bool_attr(dom, id, "aria-disabled");
    let required = dom.has_attr(id, "required") || bool_attr(dom, id, "aria-required");
    let readonly = dom.has_attr(id, "readonly") || bool_attr(dom, id, "aria-readonly");
    let level = if role == Role::Heading {
        heading_level(dom, id)
    } else {
        None
    };
    out.push(AccessibilityNode {
        node: Some(id),
        role,
        name,
        description,
        level,
        value,
        checked,
        selected,
        expanded,
        pressed,
        invalid,
        current,
        live,
        multiselectable,
        busy,
        haspopup,
        disabled,
        required,
        readonly,
        focused: focused == Some(id),
        focusable: dom.is_focusable(id),
        tab_index: dom
            .attr(id, "tabindex")
            .and_then(|value| value.trim().parse::<i32>().ok())
            .unwrap_or(0),
        children,
    });
}

fn collapse_whitespace(text: &str) -> String {
    text.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn parse_bool_attr(value: &str) -> Option<bool> {
    match value.trim().to_ascii_lowercase().as_str() {
        "true" => Some(true),
        "false" => Some(false),
        _ => None,
    }
}

fn bool_attr(dom: &Dom, id: NodeId, name: &str) -> bool {
    dom.attr(id, name)
        .and_then(parse_bool_attr)
        .unwrap_or(false)
}

fn is_hidden(dom: &Dom, id: NodeId) -> bool {
    let tag = dom.tag(id).unwrap_or("");
    if matches!(
        tag,
        "script" | "style" | "head" | "template" | "noscript" | "meta" | "link" | "title" | "br"
    ) {
        return true;
    }
    if tag == "input" && dom.input_type(id) == "hidden" {
        return true;
    }
    if dom.has_attr(id, "hidden") {
        return true;
    }
    if dom
        .attr(id, "aria-hidden")
        .and_then(parse_bool_attr)
        .unwrap_or(false)
    {
        return true;
    }
    if let Some(style) = dom.attr(id, "style") {
        let compact: String = style
            .chars()
            .filter(|ch| !ch.is_whitespace())
            .collect::<String>()
            .to_ascii_lowercase();
        if compact.contains("display:none") || compact.contains("visibility:hidden") {
            return true;
        }
    }
    false
}

fn element_role(dom: &Dom, id: NodeId) -> Role {
    if let Some(role) = dom.attr(id, "role") {
        if let Some(mapped) = aria_role(role.trim().to_ascii_lowercase().as_str()) {
            return mapped;
        }
    }
    let tag = dom.tag(id).unwrap_or("");
    match tag {
        "html" => Role::Document,
        "header" => Role::Banner,
        "nav" => Role::Navigation,
        "main" => Role::Main,
        "footer" => Role::ContentInfo,
        "aside" => Role::Region,
        "section" => {
            if dom.has_attr(id, "aria-label") || dom.has_attr(id, "aria-labelledby") {
                Role::Region
            } else {
                Role::Generic
            }
        }
        "form" => Role::Form,
        "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => Role::Heading,
        "a" => {
            if dom.has_attr(id, "href") {
                Role::Link
            } else {
                Role::Generic
            }
        }
        "button" => Role::Button,
        "input" => match dom.input_type(id).as_str() {
            "checkbox" => Role::CheckBox,
            "radio" => Role::RadioButton,
            "submit" | "reset" | "button" | "image" => Role::Button,
            "search" => Role::SearchBox,
            "range" => Role::Slider,
            _ => Role::TextBox,
        },
        "textarea" => Role::TextBox,
        "select" => {
            let size = dom
                .attr(id, "size")
                .and_then(|value| value.trim().parse::<usize>().ok())
                .unwrap_or(0);
            if dom.has_attr(id, "multiple") || size > 1 {
                Role::ListBox
            } else {
                Role::ComboBox
            }
        }
        "ul" | "ol" => Role::List,
        "menu" => Role::Menu,
        "li" => Role::ListItem,
        "option" => Role::Option,
        "img" | "svg" => Role::Image,
        "p" => Role::Paragraph,
        "table" => Role::Table,
        "tr" => Role::Row,
        "td" => Role::Cell,
        "tbody" | "thead" | "tfoot" => Role::RowGroup,
        "article" => Role::Article,
        "search" => Role::Search,
        "th" => {
            if dom
                .attr(id, "scope")
                .map(|scope| scope.trim().eq_ignore_ascii_case("row"))
                .unwrap_or(false)
            {
                Role::RowHeader
            } else {
                Role::ColumnHeader
            }
        }
        "progress" | "meter" => Role::ProgressBar,
        "fieldset" => Role::Group,
        "dialog" => Role::Dialog,
        "hr" => Role::Separator,
        _ => Role::Generic,
    }
}

fn aria_role(role: &str) -> Option<Role> {
    Some(match role {
        "document" => Role::Document,
        "banner" => Role::Banner,
        "navigation" => Role::Navigation,
        "main" => Role::Main,
        "contentinfo" => Role::ContentInfo,
        "region" => Role::Region,
        "form" => Role::Form,
        "heading" => Role::Heading,
        "link" => Role::Link,
        "button" => Role::Button,
        "textbox" => Role::TextBox,
        "searchbox" => Role::SearchBox,
        "checkbox" => Role::CheckBox,
        "switch" => Role::Switch,
        "radio" => Role::RadioButton,
        "combobox" => Role::ComboBox,
        "listbox" => Role::ListBox,
        "list" => Role::List,
        "listitem" => Role::ListItem,
        "option" => Role::Option,
        "img" => Role::Image,
        "paragraph" => Role::Paragraph,
        "table" | "grid" => Role::Table,
        "row" => Role::Row,
        "cell" | "gridcell" => Role::Cell,
        "columnheader" => Role::ColumnHeader,
        "group" => Role::Group,
        "separator" => Role::Separator,
        "dialog" | "alertdialog" => Role::Dialog,
        "slider" => Role::Slider,
        "progressbar" => Role::ProgressBar,
        "rowheader" => Role::RowHeader,
        "tab" => Role::Tab,
        "tabpanel" => Role::TabPanel,
        "tablist" => Role::TabList,
        "toolbar" => Role::Toolbar,
        "menuitem" | "menuitemcheckbox" | "menuitemradio" => Role::MenuItem,
        "menu" => Role::Menu,
        "menubar" => Role::MenuBar,
        "alert" => Role::Alert,
        "status" => Role::Status,
        "note" => Role::Note,
        "article" => Role::Article,
        "complementary" => Role::Complementary,
        "search" => Role::Search,
        "tooltip" => Role::Tooltip,
        "tree" => Role::Tree,
        "treeitem" => Role::TreeItem,
        "rowgroup" => Role::RowGroup,
        "none" | "presentation" => Role::Generic,
        "generic" => Role::Generic,
        _ => return None,
    })
}

fn heading_level(dom: &Dom, id: NodeId) -> Option<u8> {
    if let Some(level) = dom
        .attr(id, "aria-level")
        .and_then(|value| value.trim().parse::<u8>().ok())
    {
        if (1..=6).contains(&level) {
            return Some(level);
        }
    }
    match dom.tag(id)? {
        "h1" => Some(1),
        "h2" => Some(2),
        "h3" => Some(3),
        "h4" => Some(4),
        "h5" => Some(5),
        "h6" => Some(6),
        _ => None,
    }
}

fn described_by_text(dom: &Dom, id: NodeId) -> Option<String> {
    let ids = dom.attr(id, "aria-describedby")?;
    let mut parts = Vec::new();
    for token in ids.split_whitespace() {
        if let Some(target) = dom.get_element_by_id(token) {
            let text = collapse_whitespace(&dom.text_content(target));
            if !text.is_empty() {
                parts.push(text);
            }
        }
    }
    if parts.is_empty() {
        None
    } else {
        Some(parts.join(" "))
    }
}

fn labelledby_text(dom: &Dom, id: NodeId) -> Option<String> {
    let ids = dom.attr(id, "aria-labelledby")?;
    let mut parts = Vec::new();
    for token in ids.split_whitespace() {
        if let Some(target) = dom.get_element_by_id(token) {
            let text = collapse_whitespace(&dom.text_content(target));
            if !text.is_empty() {
                parts.push(text);
            }
        }
    }
    if parts.is_empty() {
        None
    } else {
        Some(parts.join(" "))
    }
}

fn label_text(dom: &Dom, id: NodeId) -> Option<String> {
    if let Some(control_id) = dom.attr(id, "id") {
        for label in dom.elements_by_tag_name("label") {
            if dom.attr(label, "for") == Some(control_id) {
                let text = collapse_whitespace(&dom.text_content(label));
                if !text.is_empty() {
                    return Some(text);
                }
            }
        }
    }
    for ancestor in dom.ancestors(id).into_iter().rev() {
        if dom.tag(ancestor) == Some("label") {
            let text = collapse_whitespace(&dom.text_content(ancestor));
            if !text.is_empty() {
                return Some(text);
            }
        }
    }
    None
}

fn document_title(dom: &Dom) -> Option<String> {
    let title = dom.elements_by_tag_name("title").into_iter().next()?;
    let text = collapse_whitespace(&dom.text_content(title));
    if text.is_empty() {
        None
    } else {
        Some(text)
    }
}

fn accessible_name(dom: &Dom, id: NodeId, role: Role) -> String {
    if let Some(text) = labelledby_text(dom, id) {
        return text;
    }
    if let Some(label) = dom.attr(id, "aria-label") {
        let label = collapse_whitespace(label);
        if !label.is_empty() {
            return label;
        }
    }
    if let Some(label) = label_text(dom, id) {
        return label;
    }
    let tag = dom.tag(id).unwrap_or("");
    if tag == "fieldset" {
        for &child in dom.children(id) {
            if dom.tag(child) == Some("legend") {
                let text = collapse_whitespace(&dom.text_content(child));
                if !text.is_empty() {
                    return text;
                }
            }
        }
    }
    if tag == "img" || tag == "area" {
        if let Some(alt) = dom.attr(id, "alt") {
            return collapse_whitespace(alt);
        }
    }
    if tag == "svg" {
        for &child in dom.children(id) {
            if dom.tag(child) == Some("title") {
                let text = collapse_whitespace(&dom.text_content(child));
                if !text.is_empty() {
                    return text;
                }
            }
        }
    }
    if tag == "input" {
        let kind = dom.input_type(id);
        if matches!(kind.as_str(), "submit" | "reset" | "button" | "image") {
            if let Some(value) = dom.attr(id, "value") {
                let value = collapse_whitespace(value);
                if !value.is_empty() {
                    return value;
                }
            }
            if kind == "image" {
                if let Some(alt) = dom.attr(id, "alt") {
                    let alt = collapse_whitespace(alt);
                    if !alt.is_empty() {
                        return alt;
                    }
                }
            }
            return match kind.as_str() {
                "submit" | "image" => "Submit".to_string(),
                "reset" => "Reset".to_string(),
                _ => String::new(),
            };
        }
    }
    if matches!(
        role,
        Role::Heading
            | Role::Link
            | Role::Button
            | Role::ListItem
            | Role::Option
            | Role::Cell
            | Role::ColumnHeader
            | Role::RowHeader
            | Role::Switch
            | Role::Tab
            | Role::MenuItem
            | Role::TreeItem
    ) {
        let text = collapse_whitespace(&dom.text_content(id));
        if !text.is_empty() {
            return text;
        }
    }
    if let Some(placeholder) = dom.attr(id, "placeholder") {
        let placeholder = collapse_whitespace(placeholder);
        if !placeholder.is_empty() {
            return placeholder;
        }
    }
    if let Some(title) = dom.attr(id, "title") {
        let title = collapse_whitespace(title);
        if !title.is_empty() {
            return title;
        }
    }
    if role == Role::Document {
        if let Some(title) = document_title(dom) {
            return title;
        }
    }
    String::new()
}

fn option_selected(dom: &Dom, id: NodeId) -> bool {
    if let Some(parent) = dom.parent(id) {
        if dom.tag(parent) == Some("select") {
            let selected = dom.selected_values(parent);
            if let Some(value) = dom.value(id) {
                return selected.iter().any(|chosen| chosen == &value);
            }
        }
    }
    dom.attr(id, "aria-selected")
        .and_then(parse_bool_attr)
        .unwrap_or_else(|| dom.has_attr(id, "selected"))
}

const ATSPI_COMPONENT: &[&str] = &["component"];
const ATSPI_TEXT: &[&str] = &["component", "text"];
const ATSPI_ACTION: &[&str] = &["component", "action"];
const ATSPI_ACTION_TEXT: &[&str] = &["component", "action", "text"];
const ATSPI_EDITABLE: &[&str] = &["component", "text", "editabletext"];
const ATSPI_EDITABLE_SELECTION: &[&str] =
    &["component", "text", "editabletext", "selection"];
const ATSPI_LINK: &[&str] = &["component", "action", "text", "hyperlink"];
const ATSPI_SELECTION: &[&str] = &["component", "text", "selection"];
const ATSPI_VALUE: &[&str] = &["component", "value"];
const ATSPI_SWITCH: &[&str] = &["component", "action", "value"];
const ATSPI_IMAGE: &[&str] = &["component", "image"];
const ATSPI_TABLE: &[&str] = &["component", "table"];
const ATSPI_DOCUMENT: &[&str] = &["component", "document"];

impl Role {
    /// The AT-SPI role name the Linux accessibility bus reports for this role.
    pub fn atspi_role_name(self) -> &'static str {
        match self {
            Role::Document => "document web",
            Role::Banner
            | Role::Navigation
            | Role::Main
            | Role::ContentInfo
            | Role::Region
            | Role::Complementary
            | Role::Search => "landmark",
            Role::Form => "form",
            Role::Heading => "heading",
            Role::Link => "link",
            Role::Button => "push button",
            Role::TextBox | Role::SearchBox => "entry",
            Role::CheckBox => "check box",
            Role::RadioButton => "radio button",
            Role::ComboBox => "combo box",
            Role::ListBox => "list box",
            Role::List => "list",
            Role::ListItem | Role::Option => "list item",
            Role::Image => "image",
            Role::Paragraph => "paragraph",
            Role::Table => "table",
            Role::Row => "table row",
            Role::Cell => "table cell",
            Role::ColumnHeader => "column header",
            Role::RowHeader => "row header",
            Role::Group | Role::RowGroup => "grouping",
            Role::Separator => "separator",
            Role::Dialog => "dialog",
            Role::Slider => "slider",
            Role::ProgressBar => "progress bar",
            Role::Switch => "toggle button",
            Role::Tab => "page tab",
            Role::TabPanel => "panel",
            Role::Toolbar => "tool bar",
            Role::MenuItem => "menu item",
            Role::Alert => "alert",
            Role::Status => "status bar",
            Role::Note => "comment",
            Role::Article => "article",
            Role::TabList => "page tab list",
            Role::Menu => "menu",
            Role::MenuBar => "menu bar",
            Role::Tooltip => "tool tip",
            Role::Tree => "tree",
            Role::TreeItem => "tree item",
            Role::Generic => "filler",
            Role::Text => "text",
        }
    }

    /// The AT-SPI interfaces this role exposes to the Linux accessibility bus.
    pub fn atspi_interfaces(self) -> &'static [&'static str] {
        match self {
            Role::Document => ATSPI_DOCUMENT,
            Role::Link => ATSPI_LINK,
            Role::Button | Role::CheckBox | Role::RadioButton | Role::MenuItem
            | Role::TreeItem | Role::Tab | Role::Option => ATSPI_ACTION_TEXT,
            Role::TextBox | Role::SearchBox => ATSPI_EDITABLE,
            Role::ComboBox => ATSPI_EDITABLE_SELECTION,
            Role::ListBox => ATSPI_SELECTION,
            Role::Slider | Role::ProgressBar => ATSPI_VALUE,
            Role::Switch => ATSPI_SWITCH,
            Role::Image => ATSPI_IMAGE,
            Role::Table => ATSPI_TABLE,
            Role::Heading
            | Role::Paragraph
            | Role::Cell
            | Role::ColumnHeader
            | Role::RowHeader
            | Role::ListItem
            | Role::Tooltip
            | Role::Status
            | Role::Alert
            | Role::Note
            | Role::Text => ATSPI_TEXT,
            Role::Row => ATSPI_ACTION,
            _ => ATSPI_COMPONENT,
        }
    }

    /// The Android widget class an `AccessibilityNodeInfo` reports for this role.
    pub fn android_class_name(self) -> &'static str {
        match self {
            Role::Document => "android.webkit.WebView",
            Role::Button | Role::MenuItem | Role::Tab | Role::TreeItem => {
                "android.widget.Button"
            }
            Role::TextBox | Role::SearchBox => "android.widget.EditText",
            Role::CheckBox => "android.widget.CheckBox",
            Role::RadioButton => "android.widget.RadioButton",
            Role::Switch => "android.widget.Switch",
            Role::ComboBox => "android.widget.Spinner",
            Role::List | Role::ListBox => "android.widget.ListView",
            Role::ListItem | Role::Option => "android.widget.TextView",
            Role::Image => "android.widget.ImageView",
            Role::Slider => "android.widget.SeekBar",
            Role::ProgressBar => "android.widget.ProgressBar",
            Role::TabList => "android.widget.TabWidget",
            Role::Table => "android.widget.TableLayout",
            Role::Row => "android.widget.TableRow",
            Role::Heading
            | Role::Paragraph
            | Role::Link
            | Role::Cell
            | Role::ColumnHeader
            | Role::RowHeader
            | Role::Tooltip
            | Role::Status
            | Role::Alert
            | Role::Note
            | Role::Separator
            | Role::Text => "android.widget.TextView",
            Role::Banner
            | Role::Navigation
            | Role::Main
            | Role::ContentInfo
            | Role::Region
            | Role::Form
            | Role::Complementary
            | Role::Search
            | Role::Article
            | Role::Group
            | Role::RowGroup
            | Role::TabPanel
            | Role::Menu
            | Role::MenuBar
            | Role::Toolbar
            | Role::Tree => "android.view.ViewGroup",
            Role::Generic | Role::Dialog => "android.view.View",
        }
    }
}

fn snapshot_quote(text: &str) -> String {
    let mut out = String::with_capacity(text.len() + 2);
    out.push('"');
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn atspi_states(node: &AccessibilityNode) -> Vec<&'static str> {
    let mut states: Vec<&'static str> = Vec::new();
    if !node.disabled {
        states.push("enabled");
    }
    if node.focusable {
        states.push("focusable");
    }
    if node.focused {
        states.push("focused");
    }
    if node.checked.is_some() {
        states.push("checkable");
    }
    if node.checked == Some(true) {
        states.push("checked");
    }
    if node.selected.is_some() {
        states.push("selectable");
    }
    if node.selected == Some(true) {
        states.push("selected");
    }
    if node.expanded.is_some() {
        states.push("expandable");
    }
    if node.expanded == Some(true) {
        states.push("expanded");
    }
    if node.expanded == Some(false) {
        states.push("collapsed");
    }
    if node.pressed == Some(true) {
        states.push("pressed");
    }
    if node.invalid == Some(true) {
        states.push("invalid");
    }
    if node.required {
        states.push("required");
    }
    if node.readonly {
        states.push("read-only");
    }
    if node.current.is_some() {
        states.push("active");
    }
    if node.live.is_some() {
        states.push("live");
    }
    if node.busy {
        states.push("busy");
    }
    if node.haspopup {
        states.push("has-popup");
    }
    states.push("showing");
    states
}

impl AccessibilityNode {
    /// Serialize this node and its subtree as an AT-SPI-style snapshot for the
    /// Linux accessibility host shell: stable handles, role names, interfaces,
    /// names/descriptions, state names and children.
    pub fn atspi_snapshot_json(&self) -> String {
        let mut next_id = 1usize;
        self.atspi_node_json(&mut next_id)
    }

    /// Build a flat, handle-indexed walker over this tree for an AT-SPI host
    /// shell. Handles match `atspi_snapshot_json` ids, so a snapshot and a
    /// walker refer to the same nodes.
    pub fn atspi_walker(&self) -> AtspiWalker {
        let mut entries = Vec::new();
        collect_atspi_walker(self, None, &mut entries);
        AtspiWalker { entries }
    }

    fn atspi_node_json(&self, next_id: &mut usize) -> String {
        let id = *next_id;
        *next_id += 1;
        let states = atspi_states(self);
        let interfaces = self
            .role
            .atspi_interfaces()
            .iter()
            .map(|name| snapshot_quote(name))
            .collect::<Vec<_>>()
            .join(",");
        let state_json = states
            .iter()
            .map(|name| snapshot_quote(name))
            .collect::<Vec<_>>()
            .join(",");
        let children = self
            .children
            .iter()
            .map(|child| child.atspi_node_json(next_id))
            .collect::<Vec<_>>()
            .join(",");
        format!(
            "{{\"id\":{id},\"role\":{},\"interfaces\":[{interfaces}],\"name\":{},\"description\":{},\"states\":[{state_json}],\"children\":[{children}]}}",
            snapshot_quote(self.role.atspi_role_name()),
            snapshot_quote(&self.name),
            snapshot_quote(&self.description),
        )
    }

    /// Serialize this node and its subtree as an Android `AccessibilityNodeInfo`
    /// snapshot (`className`, visible text, content description, clickable,
    /// editable, checkable/checked, enabled, focusable/focused, selected,
    /// scrollable and children).
    pub fn android_snapshot_json(&self) -> String {
        self.android_node_json()
    }

    fn android_node_json(&self) -> String {
        let clickable = self.role.atspi_interfaces().contains(&"action");
        let editable = matches!(self.role, Role::TextBox | Role::SearchBox | Role::ComboBox);
        let text = if editable {
            self.value.clone().unwrap_or_else(|| self.name.clone())
        } else {
            self.name.clone()
        };
        let scrollable = matches!(
            self.role,
            Role::List | Role::ListBox | Role::Table | Role::Tree | Role::TabList
        );
        let children = self
            .children
            .iter()
            .map(|child| child.android_node_json())
            .collect::<Vec<_>>()
            .join(",");
        format!(
            "{{\"className\":{},\"text\":{},\"contentDescription\":{},\"clickable\":{},\"editable\":{},\"checkable\":{},\"checked\":{},\"enabled\":{},\"focusable\":{},\"focused\":{},\"selected\":{},\"expandable\":{},\"expanded\":{},\"busy\":{},\"haspopup\":{},\"live\":{},\"scrollable\":{},\"children\":[{children}]}}",
            snapshot_quote(self.role.android_class_name()),
            snapshot_quote(&text),
            snapshot_quote(&self.description),
            clickable,
            editable,
            self.checked.is_some(),
            self.checked.unwrap_or(false),
            !self.disabled,
            self.focusable,
            self.focused,
            self.selected.unwrap_or(false),
            self.expanded.is_some(),
            self.expanded.unwrap_or(false),
            self.busy,
            self.haspopup,
            snapshot_quote(self.live.as_deref().unwrap_or("")),
            scrollable,
        )
    }
}

/// One node in the AT-SPI host walker, keyed by its stable snapshot handle.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AtspiEntry {
    pub handle: usize,
    pub parent: Option<usize>,
    pub children: Vec<usize>,
    pub node: Option<NodeId>,
    pub role: Role,
    pub name: String,
    pub description: String,
    pub states: Vec<String>,
    pub level: Option<u8>,
    pub value: Option<String>,
}

/// A flat, handle-indexed walker over the accessibility tree for the Linux
/// AT-SPI host shell. Handles match `atspi_snapshot_json` ids; resolution and
/// focus/activate actions run against the live DOM. `Default` is the empty
/// walker (a host before its first snapshot, job 00000313).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct AtspiWalker {
    entries: Vec<AtspiEntry>,
}

impl AtspiWalker {
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn root_handle(&self) -> Option<usize> {
        if self.entries.is_empty() {
            None
        } else {
            Some(1)
        }
    }

    pub fn entries(&self) -> &[AtspiEntry] {
        &self.entries
    }

    pub fn entry(&self, handle: usize) -> Option<&AtspiEntry> {
        if handle == 0 {
            return None;
        }
        self.entries.get(handle - 1)
    }

    pub fn handle_for_node(&self, node: NodeId) -> Option<usize> {
        self.entries
            .iter()
            .find(|entry| entry.node == Some(node))
            .map(|entry| entry.handle)
    }

    pub fn node_for_handle(&self, handle: usize) -> Option<NodeId> {
        self.entry(handle).and_then(|entry| entry.node)
    }

    pub fn parent(&self, handle: usize) -> Option<usize> {
        self.entry(handle).and_then(|entry| entry.parent)
    }

    pub fn children(&self, handle: usize) -> &[usize] {
        match self.entry(handle) {
            Some(entry) => entry.children.as_slice(),
            None => &[],
        }
    }

    /// The handles from the root down to `handle` (inclusive).
    pub fn path(&self, handle: usize) -> Vec<usize> {
        let mut path = Vec::new();
        let mut current = Some(handle);
        let mut guard = 0usize;
        while let Some(id) = current {
            if self.entry(id).is_none() || guard > self.entries.len() {
                break;
            }
            path.push(id);
            current = self.parent(id);
            guard += 1;
        }
        path.reverse();
        path
    }

    pub fn find_by_role(&self, role: Role) -> Vec<usize> {
        self.entries
            .iter()
            .filter(|entry| entry.role == role)
            .map(|entry| entry.handle)
            .collect()
    }

    pub fn find_by_name(&self, name: &str) -> Vec<usize> {
        self.entries
            .iter()
            .filter(|entry| entry.name == name)
            .map(|entry| entry.handle)
            .collect()
    }

    pub fn find_by_role_and_name(&self, role: Role, name: &str) -> Vec<usize> {
        self.entries
            .iter()
            .filter(|entry| entry.role == role && entry.name == name)
            .map(|entry| entry.handle)
            .collect()
    }

    pub fn focus(&self, dom: &mut Dom, handle: usize) -> bool {
        self.node_for_handle(handle)
            .map_or(false, |node| focus_accessibility_node(dom, node))
    }

    pub fn activate(&self, dom: &mut Dom, handle: usize) -> bool {
        self.node_for_handle(handle)
            .map_or(false, |node| activate_accessibility_node(dom, node))
    }

    /// Build a walker from wire entries the content process sent (job
    /// 00001428). The entries carry no DOM node ids: the host relays actions
    /// back to the content process by snapshot handle.
    pub fn from_entries(entries: Vec<AtspiEntry>) -> AtspiWalker {
        AtspiWalker { entries }
    }

    /// Serialize the walker for the host/content-process IPC (job 00001428):
    /// one line per entry with tab-separated fields;
    /// `handle parent children role name_hex description_hex states level value`.
    /// Text fields are hex-encoded so arbitrary names, descriptions and states
    /// survive the JSON line protocol with no escaping.
    pub fn to_wire(&self) -> String {
        let mut out = String::new();
        for entry in &self.entries {
            if !out.is_empty() {
                out.push('\n');
            }
            let children = entry
                .children
                .iter()
                .map(usize::to_string)
                .collect::<Vec<_>>()
                .join(",");
            let states = entry
                .states
                .iter()
                .map(|state| hex_encode(state.as_bytes()))
                .collect::<Vec<_>>()
                .join(",");
            let value = match &entry.value {
                Some(value) => format!("+{}", hex_encode(value.as_bytes())),
                None => "-".to_string(),
            };
            out.push_str(&format!(
                "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
                entry.handle,
                entry.parent.unwrap_or(0),
                children,
                entry.role.wire_name(),
                hex_encode(entry.name.as_bytes()),
                hex_encode(entry.description.as_bytes()),
                states,
                entry.level.unwrap_or(0),
                value
            ));
        }
        out
    }

    /// Rebuild a walker from [`Self::to_wire`] text; `None` when the text is
    /// malformed (job 00001428). An empty string is the empty walker.
    pub fn from_wire(text: &str) -> Option<AtspiWalker> {
        let mut entries = Vec::new();
        if text.is_empty() {
            return Some(AtspiWalker { entries });
        }
        for line in text.split('\n') {
            let fields: Vec<&str> = line.split('\t').collect();
            if fields.len() != 9 {
                return None;
            }
            let handle: usize = fields[0].parse().ok()?;
            if handle != entries.len() + 1 {
                return None;
            }
            let parent_raw: usize = fields[1].parse().ok()?;
            let parent = if parent_raw == 0 {
                None
            } else {
                Some(parent_raw)
            };
            let children = if fields[2].is_empty() {
                Vec::new()
            } else {
                fields[2]
                    .split(',')
                    .map(|value| value.parse::<usize>().ok())
                    .collect::<Option<Vec<_>>>()?
            };
            let role = Role::from_wire_name(fields[3])?;
            let name = hex_decode(fields[4])?;
            let description = hex_decode(fields[5])?;
            let states = if fields[6].is_empty() {
                Vec::new()
            } else {
                fields[6]
                    .split(',')
                    .map(hex_decode)
                    .collect::<Option<Vec<_>>>()?
            };
            let level_raw: u8 = fields[7].parse().ok()?;
            let level = if level_raw == 0 {
                None
            } else {
                Some(level_raw)
            };
            let value = match fields[8].strip_prefix('+') {
                Some(hex) => Some(hex_decode(hex)?),
                None if fields[8] == "-" => None,
                None => return None,
            };
            entries.push(AtspiEntry {
                handle,
                parent,
                children,
                node: None,
                role,
                name,
                description,
                states,
                level,
                value,
            });
        }
        Some(AtspiWalker { entries })
    }
}

impl Role {
    /// The unique wire name for a role in the host/content accessibility
    /// walker message (job 00001428). `atspi_role_name` is lossy (several
    /// roles share `landmark`), so the wire uses the variant name instead.
    pub fn wire_name(self) -> &'static str {
        match self {
            Role::Document => "document",
            Role::Banner => "banner",
            Role::Navigation => "navigation",
            Role::Main => "main",
            Role::ContentInfo => "contentinfo",
            Role::Region => "region",
            Role::Form => "form",
            Role::Heading => "heading",
            Role::Link => "link",
            Role::Button => "button",
            Role::TextBox => "textbox",
            Role::SearchBox => "searchbox",
            Role::CheckBox => "checkbox",
            Role::RadioButton => "radiobutton",
            Role::ComboBox => "combobox",
            Role::ListBox => "listbox",
            Role::List => "list",
            Role::ListItem => "listitem",
            Role::Option => "option",
            Role::Image => "image",
            Role::Paragraph => "paragraph",
            Role::Table => "table",
            Role::Row => "row",
            Role::Cell => "cell",
            Role::ColumnHeader => "columnheader",
            Role::Group => "group",
            Role::Separator => "separator",
            Role::Dialog => "dialog",
            Role::Slider => "slider",
            Role::ProgressBar => "progressbar",
            Role::Switch => "switch",
            Role::RowHeader => "rowheader",
            Role::Tab => "tab",
            Role::TabPanel => "tabpanel",
            Role::Toolbar => "toolbar",
            Role::MenuItem => "menuitem",
            Role::Alert => "alert",
            Role::Status => "status",
            Role::Note => "note",
            Role::Article => "article",
            Role::Complementary => "complementary",
            Role::Search => "search",
            Role::TabList => "tablist",
            Role::Menu => "menu",
            Role::MenuBar => "menubar",
            Role::Tooltip => "tooltip",
            Role::Tree => "tree",
            Role::TreeItem => "treeitem",
            Role::RowGroup => "rowgroup",
            Role::Generic => "generic",
            Role::Text => "text",
        }
    }

    /// Inverse of [`Self::wire_name`] for [`AtspiWalker::from_wire`].
    pub fn from_wire_name(name: &str) -> Option<Role> {
        Some(match name {
            "document" => Role::Document,
            "banner" => Role::Banner,
            "navigation" => Role::Navigation,
            "main" => Role::Main,
            "contentinfo" => Role::ContentInfo,
            "region" => Role::Region,
            "form" => Role::Form,
            "heading" => Role::Heading,
            "link" => Role::Link,
            "button" => Role::Button,
            "textbox" => Role::TextBox,
            "searchbox" => Role::SearchBox,
            "checkbox" => Role::CheckBox,
            "radiobutton" => Role::RadioButton,
            "combobox" => Role::ComboBox,
            "listbox" => Role::ListBox,
            "list" => Role::List,
            "listitem" => Role::ListItem,
            "option" => Role::Option,
            "image" => Role::Image,
            "paragraph" => Role::Paragraph,
            "table" => Role::Table,
            "row" => Role::Row,
            "cell" => Role::Cell,
            "columnheader" => Role::ColumnHeader,
            "group" => Role::Group,
            "separator" => Role::Separator,
            "dialog" => Role::Dialog,
            "slider" => Role::Slider,
            "progressbar" => Role::ProgressBar,
            "switch" => Role::Switch,
            "rowheader" => Role::RowHeader,
            "tab" => Role::Tab,
            "tabpanel" => Role::TabPanel,
            "toolbar" => Role::Toolbar,
            "menuitem" => Role::MenuItem,
            "alert" => Role::Alert,
            "status" => Role::Status,
            "note" => Role::Note,
            "article" => Role::Article,
            "complementary" => Role::Complementary,
            "search" => Role::Search,
            "tablist" => Role::TabList,
            "menu" => Role::Menu,
            "menubar" => Role::MenuBar,
            "tooltip" => Role::Tooltip,
            "tree" => Role::Tree,
            "treeitem" => Role::TreeItem,
            "rowgroup" => Role::RowGroup,
            "generic" => Role::Generic,
            "text" => Role::Text,
            _ => return None,
        })
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

fn hex_decode(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    if bytes.len() % 2 != 0 {
        return None;
    }
    let value = |byte: u8| -> Option<u8> {
        match byte {
            b'0'..=b'9' => Some(byte - b'0'),
            b'a'..=b'f' => Some(byte - b'a' + 10),
            b'A'..=b'F' => Some(byte - b'A' + 10),
            _ => None,
        }
    };
    let mut out = Vec::with_capacity(bytes.len() / 2);
    let mut index = 0;
    while index < bytes.len() {
        let high = value(bytes[index])?;
        let low = value(bytes[index + 1])?;
        out.push((high << 4) | low);
        index += 2;
    }
    String::from_utf8(out).ok()
}

fn collect_atspi_walker(
    node: &AccessibilityNode,
    parent: Option<usize>,
    entries: &mut Vec<AtspiEntry>,
) -> usize {
    let handle = entries.len() + 1;
    entries.push(AtspiEntry {
        handle,
        parent,
        children: Vec::new(),
        node: node.node,
        role: node.role,
        name: node.name.clone(),
        description: node.description.clone(),
        states: atspi_states(node)
            .into_iter()
            .map(str::to_string)
            .collect(),
        level: node.level,
        value: node.value.clone(),
    });
    let children: Vec<usize> = node
        .children
        .iter()
        .map(|child| collect_atspi_walker(child, Some(handle), entries))
        .collect();
    entries[handle - 1].children = children;
    handle
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_roles_names_and_states_from_a_form() {
        let dom = Dom::parse(
            "<html><head><title>Shop</title></head><body>\
             <header><h1>Welcome</h1></header>\
             <nav><a href=\"/home\">Home</a></nav>\
             <main><form>\
               <label for=\"q\">Search</label>\
               <input id=\"q\" type=\"search\" placeholder=\"Find\" required value=\"cats\">\
               <label><input id=\"agree\" type=\"checkbox\" checked> Agree</label>\
               <select aria-label=\"Size\"><option value=\"s\">Small</option>\
                 <option value=\"m\" selected>Medium</option></select>\
               <button type=\"submit\">Go</button>\
             </form></main>\
             <img src=\"x\" alt=\"A cat\">\
             </body></html>",
        );
        let tree = build_accessibility_tree(&dom);
        assert_eq!(tree.role, Role::Document);
        assert_eq!(tree.name, "Shop");

        let heading = tree.find_role(Role::Heading).unwrap();
        assert_eq!(heading.name, "Welcome");
        assert_eq!(heading.level, Some(1));
        assert_eq!(tree.find_role(Role::Link).unwrap().name, "Home");
        assert_eq!(tree.find_role(Role::Navigation).unwrap().name, "");

        let search = tree.find_role(Role::SearchBox).unwrap();
        assert_eq!(search.name, "Search");
        assert_eq!(search.value.as_deref(), Some("cats"));
        assert!(search.required);

        let checkbox = tree.find_role(Role::CheckBox).unwrap();
        assert_eq!(checkbox.name, "Agree");
        assert_eq!(checkbox.checked, Some(true));

        let combo = tree.find_role(Role::ComboBox).unwrap();
        assert_eq!(combo.name, "Size");
        assert_eq!(combo.value.as_deref(), Some("m"));
        let options: Vec<&AccessibilityNode> = tree
            .flatten()
            .into_iter()
            .filter(|node| node.role == Role::Option)
            .collect();
        assert_eq!(options.len(), 2);
        assert_eq!(options[0].name, "Small");
        assert_eq!(options[0].selected, Some(false));
        assert_eq!(options[1].name, "Medium");
        assert_eq!(options[1].selected, Some(true));

        assert_eq!(tree.find_role(Role::Button).unwrap().name, "Go");
        assert_eq!(tree.find_role(Role::Image).unwrap().name, "A cat");
    }

    #[test]
    fn hides_hidden_subtrees_and_unwraps_presentation_roles() {
        let dom = Dom::parse(
            "<div aria-hidden=\"true\"><button>Hidden</button></div>\
             <div role=\"presentation\"><button>Shown</button></div>\
             <div style=\"display: none\"><button>Gone</button></div>\
             <input type=\"hidden\" value=\"x\">\
             <button hidden>Nope</button>\
             <button>Yes</button>",
        );
        let tree = build_accessibility_tree(&dom);
        let names: Vec<&str> = tree
            .flatten()
            .into_iter()
            .filter(|node| node.role == Role::Button)
            .map(|node| node.name.as_str())
            .collect();
        assert_eq!(names, vec!["Shown", "Yes"]);
    }

    #[test]
    fn focus_disabled_and_aria_states_follow_the_dom() {
        let mut dom = Dom::parse(
            "<form><fieldset disabled><button id=\"b\">Send</button></fieldset>\
             <input id=\"t\" type=\"text\">\
             <button id=\"m\" aria-expanded=\"true\">Menu</button></form>",
        );
        let text = dom.get_element_by_id("t").unwrap();
        assert!(dom.focus(text));
        let tree = build_accessibility_tree(&dom);
        let textbox = tree.find_role(Role::TextBox).unwrap();
        assert!(textbox.focused);
        let button = tree.find_role(Role::Button).unwrap();
        assert_eq!(button.name, "Send");
        assert!(button.disabled);
        let menu = tree
            .flatten()
            .into_iter()
            .find(|node| node.name == "Menu")
            .unwrap();
        assert_eq!(menu.expanded, Some(true));
    }

    #[test]
    fn names_use_labelledby_aria_label_placeholder_and_roles() {
        let dom = Dom::parse(
            "<span id=\"lbl\">Email</span>\
             <input aria-labelledby=\"lbl\">\
             <input aria-label=\"Nick\">\
             <input placeholder=\"Search...\">\
             <div role=\"button\" aria-description=\"opens menu\">Open</div>\
             <img src=\"x\" alt=\"\">\
             <section aria-label=\"News\"></section>",
        );
        let tree = build_accessibility_tree(&dom);
        let names: Vec<&str> = tree
            .flatten()
            .into_iter()
            .filter(|node| node.role == Role::TextBox)
            .map(|node| node.name.as_str())
            .collect();
        assert_eq!(names, vec!["Email", "Nick", "Search..."]);
        let button = tree.find_role(Role::Button).unwrap();
        assert_eq!(button.name, "Open");
        assert_eq!(button.description, "opens menu");
        assert_eq!(tree.find_role(Role::Image).unwrap().name, "");
        assert_eq!(tree.find_role(Role::Region).unwrap().name, "News");
    }

    #[test]
    fn aria_states_and_roles_follow_the_dom() {
        let dom = Dom::parse(
            "<html><body><div id=\"root\">\
             <button id=\"toggle\" aria-pressed=\"true\">Mute</button>\
             <button id=\"mixed\" aria-pressed=\"mixed\">Mix</button>\
             <input id=\"range\" type=\"range\" aria-valuenow=\"42\">\
             <progress id=\"load\" value=\"7\" max=\"10\"></progress>\
             <div id=\"status\" aria-live=\"polite\" aria-current=\"page\" aria-invalid=\"true\">Saved</div>\
             <div role=\"listbox\" id=\"pick\" aria-multiselectable=\"true\">\
               <div role=\"option\" id=\"opt\" aria-selected=\"true\" aria-checked=\"true\">A</div>\
             </div>\
             <div role=\"switch\" id=\"sw\" aria-checked=\"true\">Light</div>\
             <table><tr><th id=\"head\" scope=\"row\">Row</th><th id=\"col\">Col</th></tr>\
               <tr><td>c</td></tr></table>\
             <div role=\"tabpanel\" id=\"panel\"><div role=\"tab\" id=\"tab\">Tab 1</div></div>\
             <div role=\"toolbar\" id=\"bar\"><div role=\"menuitem\" id=\"item\">Cut</div></div>\
             </div></body></html>",
        );
        let tree = build_accessibility_tree(&dom);
        let flat = tree.flatten();
        let by_id = |name: &str| {
            let id = dom.get_element_by_id(name).unwrap();
            flat.iter()
                .copied()
                .find(|node| node.node == Some(id))
                .unwrap()
        };
        assert_eq!(by_id("toggle").pressed, Some(true));
        assert_eq!(by_id("mixed").pressed, None);
        let range = by_id("range");
        assert_eq!(range.role, Role::Slider);
        assert_eq!(range.value.as_deref(), Some("42"));
        let load = by_id("load");
        assert_eq!(load.role, Role::ProgressBar);
        assert_eq!(load.value.as_deref(), Some("7"));
        let status = by_id("status");
        assert_eq!(status.live.as_deref(), Some("polite"));
        assert_eq!(status.current.as_deref(), Some("page"));
        assert_eq!(status.invalid, Some(true));
        let pick = by_id("pick");
        assert_eq!(pick.role, Role::ListBox);
        assert!(pick.multiselectable);
        let opt = by_id("opt");
        assert_eq!(opt.role, Role::Option);
        assert_eq!(opt.selected, Some(true));
        assert_eq!(opt.checked, Some(true));
        let sw = by_id("sw");
        assert_eq!(sw.role, Role::Switch);
        assert_eq!(sw.checked, Some(true));
        assert_eq!(sw.name, "Light");
        assert_eq!(by_id("head").role, Role::RowHeader);
        assert_eq!(by_id("col").role, Role::ColumnHeader);
        assert_eq!(by_id("panel").role, Role::TabPanel);
        assert_eq!(by_id("tab").role, Role::Tab);
        assert_eq!(by_id("bar").role, Role::Toolbar);
        let item = by_id("item");
        assert_eq!(item.role, Role::MenuItem);
        assert_eq!(item.name, "Cut");

        let false_dom = Dom::parse(
            "<div aria-invalid=\"false\" aria-current=\"false\" aria-live=\"off\">x</div>",
        );
        let false_tree = build_accessibility_tree(&false_dom);
        let root = false_dom.document_element();
        let node = false_tree
            .flatten()
            .into_iter()
            .find(|node| node.node == root)
            .unwrap();
        assert_eq!(node.invalid, Some(false));
        assert_eq!(node.current, None);
        assert_eq!(node.live, None);
    }

    #[test]
    fn aria_describedby_landmark_roles_and_live_defaults() {
        let dom = Dom::parse(
            "<article id=\"art\" aria-describedby=\"d1 d2\" aria-labelledby=\"lbl\">\
               <span id=\"lbl\">News</span></article>\
             <span id=\"d1\">first line</span><span id=\"d2\">second</span>\
             <div role=\"alert\" id=\"alert\">Saved</div>\
             <div role=\"status\" id=\"status\">Ready</div>\
             <div role=\"tooltip\" id=\"tip\">Help text</div>\
             <div role=\"tablist\" id=\"tabs\"><div role=\"tab\" id=\"tab1\">One</div></div>\
             <div role=\"menu\" id=\"menu\" aria-live=\"off\">\
               <div role=\"menuitem\" id=\"mi\">Open</div></div>\
             <div role=\"tree\" id=\"tree\"><div role=\"treeitem\" id=\"treeitem\">Node</div></div>\
             <table><tbody id=\"body\"><tr><td>c</td></tr></tbody></table>\
             <search id=\"s\"></search>\
             <button id=\"b\" title=\"Tip\">Go</button>\
             <div role=\"complementary\" aria-label=\"Side\" id=\"comp\"></div>",
        );
        let tree = build_accessibility_tree(&dom);
        let flat = tree.flatten();
        let by_id = |name: &str| {
            let id = dom.get_element_by_id(name).unwrap();
            flat.iter()
                .copied()
                .find(|node| node.node == Some(id))
                .unwrap()
        };
        let art = by_id("art");
        assert_eq!(art.role, Role::Article);
        assert_eq!(art.name, "News");
        assert_eq!(art.description, "first line second");
        assert_eq!(by_id("alert").role, Role::Alert);
        assert_eq!(by_id("alert").live.as_deref(), Some("assertive"));
        assert_eq!(by_id("status").role, Role::Status);
        assert_eq!(by_id("status").live.as_deref(), Some("polite"));
        assert_eq!(by_id("tip").role, Role::Tooltip);
        assert_eq!(by_id("tabs").role, Role::TabList);
        assert_eq!(by_id("tab1").role, Role::Tab);
        assert_eq!(by_id("menu").role, Role::Menu);
        assert_eq!(by_id("menu").live, None);
        assert_eq!(by_id("mi").role, Role::MenuItem);
        assert_eq!(by_id("mi").name, "Open");
        assert_eq!(by_id("tree").role, Role::Tree);
        assert_eq!(by_id("treeitem").role, Role::TreeItem);
        assert_eq!(by_id("treeitem").name, "Node");
        assert_eq!(by_id("body").role, Role::RowGroup);
        assert_eq!(by_id("s").role, Role::Search);
        assert_eq!(by_id("b").description, "Tip");
        assert_eq!(by_id("comp").role, Role::Complementary);
    }

    #[test]
    fn focus_navigation_follows_tab_order_and_skips_hidden_and_disabled() {
        let mut dom = Dom::parse(
            "<div><button id=\"first\" tabindex=\"1\">First</button>\
             <input id=\"text\">\
             <button id=\"disabled\" disabled>No</button>\
             <a id=\"link\" href=\"/x\">Link</a>\
             <div hidden><button id=\"hidden\">Hidden</button></div>\
             <button id=\"last\" tabindex=\"2\">Last</button></div>",
        );
        let tree = build_accessibility_tree(&dom);
        let names: Vec<&str> = tree
            .focusable_nodes()
            .into_iter()
            .map(|node| node.name.as_str())
            .collect();
        assert_eq!(names, vec!["First", "Last", "", "Link"]);
        let first = dom.get_element_by_id("first").unwrap();
        let last = dom.get_element_by_id("last").unwrap();
        let text = dom.get_element_by_id("text").unwrap();
        let link = dom.get_element_by_id("link").unwrap();
        let disabled = dom.get_element_by_id("disabled").unwrap();
        let hidden = dom.get_element_by_id("hidden").unwrap();
        assert_eq!(tree.next_focusable(None, true).unwrap().node, Some(first));
        assert_eq!(tree.next_focusable(Some(first), true).unwrap().node, Some(last));
        assert_eq!(tree.next_focusable(Some(last), true).unwrap().node, Some(text));
        assert_eq!(tree.next_focusable(Some(text), true).unwrap().node, Some(link));
        assert_eq!(tree.next_focusable(Some(link), true).unwrap().node, Some(first));
        assert_eq!(tree.next_focusable(Some(first), false).unwrap().node, Some(link));
        assert_eq!(tree.next_focusable(None, false).unwrap().node, Some(link));
        assert!(tree.focused_node().is_none());
        assert!(focus_accessibility_node(&mut dom, text));
        let tree = build_accessibility_tree(&dom);
        assert_eq!(tree.focused_node().unwrap().node, Some(text));
        assert!(!focus_accessibility_node(&mut dom, disabled));
        assert!(!focus_accessibility_node(&mut dom, hidden));
    }

    #[test]
    fn accessibility_activation_clicks_controls_and_refuses_disabled() {
        let mut dom = Dom::parse(
            "<label><input id=\"c\" type=\"checkbox\"> Agree</label>\
             <button id=\"b\">Go</button>\
             <button id=\"off\" disabled>Off</button>",
        );
        let checkbox = dom.get_element_by_id("c").unwrap();
        assert!(!dom.checked(checkbox));
        assert!(activate_accessibility_node(&mut dom, checkbox));
        assert!(dom.checked(checkbox));
        let button = dom.get_element_by_id("b").unwrap();
        assert!(activate_accessibility_node(&mut dom, button));
        let disabled = dom.get_element_by_id("off").unwrap();
        assert!(!activate_accessibility_node(&mut dom, disabled));
    }

    #[test]
    fn atspi_roles_and_interfaces_cover_the_tree() {
        assert_eq!(Role::Button.atspi_role_name(), "push button");
        assert_eq!(Role::TextBox.atspi_role_name(), "entry");
        assert_eq!(Role::Heading.atspi_role_name(), "heading");
        assert_eq!(Role::Link.atspi_role_name(), "link");
        assert_eq!(Role::Document.atspi_role_name(), "document web");
        assert_eq!(Role::Banner.atspi_role_name(), "landmark");
        assert_eq!(Role::Slider.atspi_role_name(), "slider");
        assert_eq!(Role::Switch.atspi_role_name(), "toggle button");
        assert!(Role::Button.atspi_interfaces().contains(&"action"));
        assert!(Role::Button.atspi_interfaces().contains(&"text"));
        assert!(Role::Button.atspi_interfaces().contains(&"component"));
        assert!(Role::TextBox.atspi_interfaces().contains(&"editabletext"));
        assert!(Role::Link.atspi_interfaces().contains(&"hyperlink"));
        assert!(Role::Slider.atspi_interfaces().contains(&"value"));
        assert!(Role::Image.atspi_interfaces().contains(&"image"));
        assert!(Role::Table.atspi_interfaces().contains(&"table"));
        assert!(Role::Document.atspi_interfaces().contains(&"document"));
        assert_eq!(Role::TextBox.android_class_name(), "android.widget.EditText");
        assert_eq!(Role::Button.android_class_name(), "android.widget.Button");
        assert_eq!(Role::Slider.android_class_name(), "android.widget.SeekBar");
    }

    #[test]
    fn atspi_snapshot_serializes_roles_states_and_children() {
        let dom = Dom::parse(
            "<html><body><button id=\"go\">Go</button>\
             <button id=\"off\" disabled>Off</button>\
             <a id=\"link\" href=\"/x\">Docs</a>\
             <input id=\"name\" value=\"Ada\" aria-label=\"Name\">\
             <input id=\"agree\" type=\"checkbox\" checked aria-label=\"Agree\"></body></html>",
        );
        let snapshot = build_accessibility_tree(&dom).atspi_snapshot_json();
        assert!(snapshot.contains("\"id\":1"), "root gets handle 1: {snapshot}");
        assert!(snapshot.contains("\"role\":\"document web\""), "{snapshot}");
        assert!(snapshot.contains("\"role\":\"push button\""), "{snapshot}");
        assert!(snapshot.contains("\"name\":\"Go\""), "{snapshot}");
        assert!(
            snapshot.contains("\"interfaces\":[\"component\",\"action\",\"text\"]"),
            "{snapshot}"
        );
        assert!(snapshot.contains("\"role\":\"link\""), "{snapshot}");
        assert!(snapshot.contains("\"hyperlink\""), "{snapshot}");
        assert!(snapshot.contains("\"role\":\"entry\""), "{snapshot}");
        assert!(snapshot.contains("\"editabletext\""), "{snapshot}");
        assert!(snapshot.contains("\"role\":\"check box\""), "{snapshot}");
        assert!(snapshot.contains("\"checkable\""), "{snapshot}");
        assert!(snapshot.contains("\"checked\""), "{snapshot}");
        assert!(snapshot.contains("\"showing\""), "{snapshot}");
        let off = Dom::parse("<html><body><button disabled>Off</button></body></html>");
        let off_json = build_accessibility_tree(&off).atspi_snapshot_json();
        assert!(
            off_json.contains("\"name\":\"Off\",\"description\":\"\",\"states\":[\"showing\"]"),
            "disabled button has no enabled state: {off_json}"
        );
        let escaped = Dom::parse("<html><body><button aria-label='a \"b\" c'>x</button></body></html>");
        let escaped_json = build_accessibility_tree(&escaped).atspi_snapshot_json();
        assert!(escaped_json.contains("a \\\"b\\\" c"), "{escaped_json}");
    }

    #[test]
    fn android_snapshot_maps_widgets_and_properties() {
        let dom = Dom::parse(
            "<html><body><input id=\"name\" value=\"Ada\" aria-label=\"Name\">\
             <button id=\"go\">Go</button>\
             <input id=\"agree\" type=\"checkbox\" checked aria-label=\"Agree\">\
             <ul role=\"list\" aria-label=\"Items\"><li>One</li></ul>\
             <div title=\"Tip\" id=\"tip\">Body</div></body></html>",
        );
        let snapshot = build_accessibility_tree(&dom).android_snapshot_json();
        assert!(snapshot.contains("\"className\":\"android.webkit.WebView\""), "{snapshot}");
        assert!(snapshot.contains("\"className\":\"android.widget.EditText\""), "{snapshot}");
        assert!(snapshot.contains("\"className\":\"android.widget.Button\""), "{snapshot}");
        assert!(snapshot.contains("\"className\":\"android.widget.CheckBox\""), "{snapshot}");
        assert!(snapshot.contains("\"className\":\"android.widget.ListView\""), "{snapshot}");
        assert!(snapshot.contains("\"className\":\"android.widget.TextView\""), "{snapshot}");
        assert!(snapshot.contains("\"text\":\"Ada\""), "{snapshot}");
        assert!(snapshot.contains("\"editable\":true"), "{snapshot}");
        assert!(snapshot.contains("\"clickable\":true"), "{snapshot}");
        assert!(snapshot.contains("\"checkable\":true"), "{snapshot}");
        assert!(snapshot.contains("\"checked\":true"), "{snapshot}");
        assert!(snapshot.contains("\"scrollable\":true"), "{snapshot}");
        assert!(snapshot.contains("\"contentDescription\":\"Tip\""), "{snapshot}");
        let off = Dom::parse("<html><body><button disabled>Off</button></body></html>");
        let off_json = build_accessibility_tree(&off).android_snapshot_json();
        assert!(off_json.contains("\"enabled\":false"), "{off_json}");
    }

    #[test]
    fn manager_aria_gaps_selected_expanded_busy_and_names_are_covered() {
        let dom = Dom::parse(
            "<html><body>\
             <div role=\"tablist\" aria-label=\"Views\">\
               <div role=\"tab\" id=\"on\" aria-selected=\"true\">Summary</div>\
               <div role=\"tab\" id=\"off\" aria-selected=\"false\">Details</div>\
             </div>\
             <button id=\"menu\" aria-haspopup=\"menu\" aria-expanded=\"true\">File</button>\
             <button id=\"more\" aria-haspopup=\"true\" aria-expanded=\"false\">More</button>\
             <div role=\"status\" id=\"save\" aria-live=\"polite\" aria-busy=\"true\">Saving</div>\
             <a href=\"/\" id=\"now\" aria-current=\"page\">Home</a>\
             <div role=\"listbox\"><div role=\"option\" id=\"opt\" aria-selected=\"true\">A</div></div>\
             <div role=\"row\" id=\"row\" aria-selected=\"true\">\
               <div role=\"gridcell\" id=\"cell\" aria-selected=\"true\">c</div></div>\
             <fieldset><legend>Shipping address</legend><input aria-label=\"Street\"></fieldset>\
             <svg width=\"10\" height=\"10\"><title>Status icon</title><rect width=\"10\" height=\"10\"/></svg>\
             </body></html>",
        );
        let tree = build_accessibility_tree(&dom);
        let flat = tree.flatten();
        let by_id = |name: &str| {
            let id = dom.get_element_by_id(name).unwrap();
            flat.iter()
                .copied()
                .find(|node| node.node == Some(id))
                .unwrap()
        };
        assert_eq!(by_id("on").selected, Some(true));
        assert_eq!(by_id("off").selected, Some(false));
        assert_eq!(by_id("opt").selected, Some(true));
        assert_eq!(by_id("row").selected, Some(true));
        assert_eq!(by_id("cell").selected, Some(true));
        let menu = by_id("menu");
        assert_eq!(menu.expanded, Some(true));
        assert!(menu.haspopup);
        let more = by_id("more");
        assert_eq!(more.expanded, Some(false));
        assert!(more.haspopup);
        let save = by_id("save");
        assert!(save.busy);
        assert_eq!(save.live.as_deref(), Some("polite"));
        assert_eq!(by_id("now").current.as_deref(), Some("page"));
        assert_eq!(tree.find_role(Role::Group).unwrap().name, "Shipping address");
        assert_eq!(tree.find_role(Role::Image).unwrap().name, "Status icon");

        let snapshot = tree.atspi_snapshot_json();
        for needle in [
            "\"expandable\",\"expanded\"",
            "\"expandable\",\"collapsed\"",
            "\"busy\"",
            "\"live\"",
            "\"active\"",
            "\"has-popup\"",
            "\"selectable\",\"selected\"",
        ] {
            assert!(snapshot.contains(needle), "atspi snapshot misses {needle}: {snapshot}");
        }
        let android = tree.android_snapshot_json();
        for needle in [
            "\"selected\":true",
            "\"expandable\":true,\"expanded\":false",
            "\"busy\":true",
            "\"haspopup\":true",
            "\"live\":\"polite\"",
        ] {
            assert!(android.contains(needle), "android snapshot misses {needle}: {android}");
        }
    }

    #[test]
    fn atspi_walker_resolves_handles_parents_children_and_actions() {
        let mut dom = Dom::parse(
            "<html><body><main><button id=\"go\" aria-label=\"Go\">Go</button>\
             <input id=\"name\" aria-label=\"Name\">\
             <button id=\"off\" disabled aria-label=\"Off\">Off</button>\
             </main></body></html>",
        );
        let tree = build_accessibility_tree(&dom);
        let walker = tree.atspi_walker();
        assert_eq!(walker.len(), tree.flatten().len());
        assert_eq!(walker.root_handle(), Some(1));
        assert_eq!(walker.entry(1).unwrap().role, Role::Document);
        assert_eq!(walker.parent(1), None);
        let go = dom.get_element_by_id("go").unwrap();
        let go_handle = walker.handle_for_node(go).unwrap();
        assert_eq!(walker.node_for_handle(go_handle), Some(go));
        let entry = walker.entry(go_handle).unwrap();
        assert_eq!(entry.role, Role::Button);
        assert_eq!(entry.name, "Go");
        assert!(entry.states.contains(&"enabled".to_string()));
        assert!(entry.states.contains(&"showing".to_string()));
        assert!(walker
            .children(entry.parent.unwrap())
            .contains(&go_handle));
        assert_eq!(walker.path(go_handle).first(), Some(&1));
        assert_eq!(walker.path(go_handle).last(), Some(&go_handle));
        assert_eq!(walker.find_by_role(Role::Button), vec![go_handle, walker.handle_for_node(dom.get_element_by_id("off").unwrap()).unwrap()]);
        assert_eq!(walker.find_by_role_and_name(Role::Button, "Go"), vec![go_handle]);
        assert!(walker.find_by_name("Missing").is_empty());
        assert!(walker.entry(0).is_none());
        assert!(walker.entry(walker.len() + 1).is_none());
        assert_eq!(walker.node_for_handle(walker.len() + 1), None);
        let snapshot = tree.atspi_snapshot_json();
        assert!(snapshot.contains(&format!("\"id\":{go_handle},\"role\":\"push button\"")));
        let input = dom.get_element_by_id("name").unwrap();
        let input_handle = walker.handle_for_node(input).unwrap();
        assert!(walker.focus(&mut dom, input_handle));
        assert_eq!(dom.active_element(), Some(input));
        assert!(walker.activate(&mut dom, go_handle));
        let off_handle = walker
            .handle_for_node(dom.get_element_by_id("off").unwrap())
            .unwrap();
        assert!(!walker.activate(&mut dom, off_handle));
        assert!(!walker.focus(&mut dom, 0));
        assert!(!walker.focus(&mut dom, walker.len() + 1));
    }

    #[test]
    fn walker_wire_round_trips_entries_and_rejects_malformed_text() {
        let dom = Dom::parse(
            "<html><body><main><button aria-label=\"Go\">Go</button>\
             <input aria-label=\"Name\" value=\"cats\">\
             <h2>Title</h2></main></body></html>",
        );
        let tree = build_accessibility_tree(&dom);
        let walker = tree.atspi_walker();
        let wire = walker.to_wire();
        let back = AtspiWalker::from_wire(&wire).expect("wire parses");
        assert_eq!(back.entries().len(), walker.entries().len());
        for (original, decoded) in walker.entries().iter().zip(back.entries()) {
            assert_eq!(decoded.handle, original.handle);
            assert_eq!(decoded.parent, original.parent);
            assert_eq!(decoded.children, original.children);
            assert_eq!(decoded.role, original.role);
            assert_eq!(decoded.name, original.name);
            assert_eq!(decoded.description, original.description);
            assert_eq!(decoded.states, original.states);
            assert_eq!(decoded.level, original.level);
            assert_eq!(decoded.value, original.value);
            assert!(decoded.node.is_none(), "wire entries carry no DOM node ids");
        }
        assert_eq!(
            Role::from_wire_name(Role::Table.wire_name()),
            Some(Role::Table)
        );
        assert_eq!(Role::from_wire_name("not-a-role"), None);
        assert!(AtspiWalker::from_wire("")
            .is_some_and(|walker| walker.is_empty()));
        assert!(AtspiWalker::from_wire("bad\tline").is_none());
        assert!(AtspiWalker::from_wire("2\t0\t\tdocument\t\t\t\t0\t-").is_none());
    }
}
