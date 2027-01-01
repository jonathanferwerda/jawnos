//! The live DOM for `jawn-web` (A2).
//!
//! The HTML parser produces an immutable tree; this module turns it into an
//! arena of mutable nodes with stable [`NodeId`] handles, parent/child links,
//! attribute and text mutation, id/tag/selector queries, and style/layout
//! invalidation flags a renderer can consume. Event listeners live in
//! `events.rs` and form state in `forms.rs`; both are fields on [`Dom`].

use std::cell::RefCell;
use std::collections::HashMap;
use std::fmt;
use std::rc::Rc;

use crate::css::{CompoundSelector, Selector, SelectorTarget};
use crate::events::{Listener, ListenerId};
use crate::forms::ElementState;
use jawn_web_text::html::{self, Document, Element, Node as HtmlNode};

/// A stable handle to a DOM node (its index in the arena).
pub type NodeId = usize;

/// The document root handle.
pub const DOCUMENT: NodeId = 0;

/// Compiled CSS selector cache for live-DOM matching. A Manager page registers
/// ~2k delegated `$(document).on('click', selector, fn)` handlers and each
/// click calls `closest(selector)` for every handler and ancestor; without a
/// cache `Selector::parse` ran ~20k times per click (job 00001138).
thread_local! {
    static SELECTOR_CACHE: RefCell<HashMap<String, Option<Rc<Selector>>>> =
        RefCell::new(HashMap::new());
}

/// Cap on distinct selector strings kept in the per-thread compiled cache.
const SELECTOR_CACHE_LIMIT: usize = 4096;

/// Parse a CSS selector once and reuse the compiled matcher from the
/// per-thread cache, so repeated `matches`/`closest` calls over the same
/// selector do not re-parse it.
pub fn compile_selector(selector: &str) -> Option<Rc<Selector>> {
    if let Some(cached) = SELECTOR_CACHE.with(|cache| cache.borrow().get(selector).cloned()) {
        return cached;
    }
    let parsed = Selector::parse(selector).map(Rc::new);
    SELECTOR_CACHE.with(|cache| {
        let mut map = cache.borrow_mut();
        if map.len() >= SELECTOR_CACHE_LIMIT {
            map.clear();
        }
        map.insert(selector.to_string(), parsed.clone());
    });
    parsed
}

/// A refused DOM operation (missing node, cycle, bad parent, ...).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DomError {
    pub message: String,
}

impl DomError {
    fn new(message: impl Into<String>) -> DomError {
        DomError {
            message: message.into(),
        }
    }
}

impl fmt::Display for DomError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}

impl std::error::Error for DomError {}

/// What must be recomputed after a DOM mutation.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Invalidation {
    pub style: bool,
    pub layout: bool,
}

impl Invalidation {
    pub const NONE: Invalidation = Invalidation {
        style: false,
        layout: false,
    };

    pub fn is_clean(self) -> bool {
        !self.style && !self.layout
    }

    pub fn merge(&mut self, other: Invalidation) {
        self.style |= other.style;
        self.layout |= other.layout;
    }
}

/// An element in the live DOM (attributes and tag; children live on the node).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DomElement {
    pub tag: String,
    pub attrs: Vec<(String, String)>,
}

impl DomElement {
    pub fn new(tag: &str) -> DomElement {
        DomElement {
            tag: tag.to_ascii_lowercase(),
            attrs: Vec::new(),
        }
    }

    pub fn attr(&self, name: &str) -> Option<&str> {
        self.attrs
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.as_str())
    }

    pub fn id(&self) -> Option<&str> {
        self.attr("id")
    }

    pub fn has_class(&self, class: &str) -> bool {
        self.attr("class")
            .map_or(false, |value| value.split_whitespace().any(|name| name == class))
    }

    pub fn classes(&self) -> Vec<&str> {
        self.attr("class")
            .map(|value| value.split_whitespace().collect())
            .unwrap_or_default()
    }
}

impl SelectorTarget for DomElement {
    fn tag_name(&self) -> &str {
        &self.tag
    }

    fn element_id(&self) -> Option<&str> {
        self.id()
    }

    fn has_name_class(&self, class: &str) -> bool {
        self.has_class(class)
    }

    fn attribute(&self, name: &str) -> Option<&str> {
        self.attr(name)
    }

    fn is_required(&self) -> bool {
        matches!(self.tag.as_str(), "input" | "select" | "textarea")
            && self.attr("required").is_some()
    }

    fn is_optional(&self) -> bool {
        matches!(self.tag.as_str(), "input" | "select" | "textarea")
            && self.attr("required").is_none()
    }

    fn is_read_write(&self) -> bool {
        (matches!(self.tag.as_str(), "input" | "textarea")
            && self.attr("readonly").is_none()
            && self.attr("disabled").is_none())
            || self
                .attr("contenteditable")
                .map_or(false, |value| !value.eq_ignore_ascii_case("false"))
    }

    fn is_enabled(&self) -> bool {
        matches!(
            self.tag.as_str(),
            "input" | "button" | "select" | "textarea" | "option" | "optgroup" | "fieldset"
        ) && self.attr("disabled").is_none()
    }

    fn range_status(&self) -> Option<bool> {
        if self.tag != "input" {
            return None;
        }
        let kind = self.attr("type").unwrap_or("text").to_ascii_lowercase();
        let value = self.attr("value").unwrap_or("").to_string();
        let checked = self.attr("checked").is_some();
        crate::forms::control_range_status(&self.tag, &kind, &value, checked, |name| {
            self.attr(name).map(|value| value.to_string())
        })
    }
}

/// What a node is.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NodeKind {
    Document,
    Element(DomElement),
    Text(String),
    Comment(String),
}

/// One DOM node: its kind, children and parent link.
#[derive(Clone, Debug)]
pub struct DomNode {
    pub parent: Option<NodeId>,
    pub children: Vec<NodeId>,
    pub kind: NodeKind,
}

impl DomNode {
    pub fn is_element(&self) -> bool {
        matches!(self.kind, NodeKind::Element(_))
    }

    pub fn tag(&self) -> Option<&str> {
        match &self.kind {
            NodeKind::Element(element) => Some(&element.tag),
            _ => None,
        }
    }

    pub fn element(&self) -> Option<&DomElement> {
        match &self.kind {
            NodeKind::Element(element) => Some(element),
            _ => None,
        }
    }

    pub fn text(&self) -> Option<&str> {
        match &self.kind {
            NodeKind::Text(text) => Some(text),
            _ => None,
        }
    }
}

/// The kind of DOM change recorded for a mutation log or observer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MutationKind {
    ChildList,
    Attributes,
    CharacterData,
}

/// One recorded DOM mutation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MutationRecord {
    pub kind: MutationKind,
    pub target: NodeId,
    pub added: Vec<NodeId>,
    pub removed: Vec<NodeId>,
    pub attribute_name: Option<String>,
    pub old_value: Option<String>,
}

/// A handle returned by [`Dom::add_mutation_observer`].
pub type MutationObserverId = u64;

/// What a mutation observer listens for, matching the DOM `MutationObserverInit`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct MutationObserverInit {
    pub child_list: bool,
    pub attributes: bool,
    pub character_data: bool,
    pub subtree: bool,
    /// Only report these attribute names (lower-cased); `None` reports all.
    pub attribute_filter: Option<Vec<String>>,
    pub attribute_old_value: bool,
    pub character_data_old_value: bool,
}

impl MutationObserverInit {
    pub fn new() -> MutationObserverInit {
        MutationObserverInit::default()
    }

    pub fn child_list(mut self) -> MutationObserverInit {
        self.child_list = true;
        self
    }

    pub fn attributes(mut self) -> MutationObserverInit {
        self.attributes = true;
        self
    }

    pub fn character_data(mut self) -> MutationObserverInit {
        self.character_data = true;
        self
    }

    pub fn subtree(mut self) -> MutationObserverInit {
        self.subtree = true;
        self
    }

    pub fn attribute_filter(mut self, names: &[&str]) -> MutationObserverInit {
        self.attribute_filter = Some(
            names
                .iter()
                .map(|name| name.to_ascii_lowercase())
                .collect(),
        );
        self
    }

    pub fn attribute_old_value(mut self) -> MutationObserverInit {
        self.attribute_old_value = true;
        self
    }

    pub fn character_data_old_value(mut self) -> MutationObserverInit {
        self.character_data_old_value = true;
        self
    }
}

/// A mutation observer callback: the queued records and the live DOM.
pub type ObserverCallback = Box<dyn FnMut(&[MutationRecord], &mut Dom)>;

pub struct MutationObserver {
    pub target: NodeId,
    pub init: MutationObserverInit,
    pub callback: Rc<RefCell<ObserverCallback>>,
    pub pending: Vec<MutationRecord>,
}

/// The live document tree plus listeners, observers, form state and dirty flags.
pub struct Dom {
    pub nodes: Vec<DomNode>,
    pub listeners: HashMap<ListenerId, Listener>,
    pub next_listener_id: u64,
    pub observers: HashMap<MutationObserverId, MutationObserver>,
    pub next_observer_id: u64,
    pub form_state: HashMap<NodeId, ElementState>,
    /// Stored `(scrollLeft, scrollTop)` per element, non-negative pixels.
    pub scroll_state: HashMap<NodeId, (i32, i32)>,
    pub pointer_captures: HashMap<u32, crate::events::PointerCapture>,
    pub drag_anchor: Option<(NodeId, usize)>,
    /// Target (and button code) of the currently pressed pointer button;
    /// `click` fires on release only when press and release hit the same
    /// node (job 00000660).
    pub press_target: Option<(NodeId, i16)>,
    /// Last completed click and when it landed, for `dblclick` synthesis.
    pub last_click: Option<(NodeId, std::time::Instant)>,
    /// Enqueue time of the input event being handled, when the host worker
    /// stamps it; click/dblclick timing uses it so a slow pump turn between
    /// two queued clicks does not turn a double-click into two clicks.
    pub input_time: Option<std::time::Instant>,
    pub active_element: Option<NodeId>,
    pub mutations: Vec<MutationRecord>,
    pub revision: u64,
    /// Bumped only when a mutation can change computed style (structure,
    /// attributes or text content's emptiness), not a plain text value update.
    /// The layout style cache keys on it so the 1 Hz clock text change reuses
    /// every element's computed style.
    pub style_revision: u64,
    pub invalidation: Invalidation,
    pub event_trace: Option<Vec<(NodeId, crate::events::Event)>>,
    pub document_selection: crate::selection::DocumentSelection,
    pub design_mode: bool,
    pub focused: bool,
    pub max_nodes: usize,
}

impl Default for Dom {
    fn default() -> Dom {
        Dom::new()
    }
}

impl Dom {
    /// An empty document with only the root node.
    pub fn new() -> Dom {
        Dom {
            nodes: vec![DomNode {
                parent: None,
                children: Vec::new(),
                kind: NodeKind::Document,
            }],
            listeners: HashMap::new(),
            next_listener_id: 1,
            observers: HashMap::new(),
            next_observer_id: 1,
            form_state: HashMap::new(),
            scroll_state: HashMap::new(),
            pointer_captures: HashMap::new(),
            active_element: None,
            drag_anchor: None,
            press_target: None,
            last_click: None,
            input_time: None,
            mutations: Vec::new(),
            revision: 0,
            style_revision: 0,
            invalidation: Invalidation::NONE,
            event_trace: None,
            document_selection: crate::selection::DocumentSelection::default(),
            design_mode: false,
            focused: true,
            max_nodes: html::DEFAULT_MAX_NODES,
        }
    }

    /// Parse an HTML document into a live DOM with a node budget (A4.4).
    pub fn parse(html_text: &str) -> Dom {
        let document = html::parse(html_text);
        let mut dom = Dom::new();
        dom.add_html_children(DOCUMENT, &document.children);
        dom
    }

    /// Parse an HTML document keeping at most `max_nodes` live nodes.
    pub fn parse_with_limit(html_text: &str, max_nodes: usize) -> Dom {
        let max_nodes = max_nodes.max(1);
        let document = html::parse_with_limit(html_text, max_nodes.saturating_sub(1));
        let mut dom = Dom::new();
        dom.max_nodes = max_nodes;
        dom.add_html_children(DOCUMENT, &document.children);
        dom
    }

    /// The page's live-DOM node cap.
    pub fn max_nodes(&self) -> usize {
        self.max_nodes
    }

    pub fn node_count(&self) -> usize {
        self.nodes.len()
    }

    pub fn at_node_limit(&self) -> bool {
        self.nodes.len() >= self.max_nodes
    }

    pub fn remaining_nodes(&self) -> usize {
        self.max_nodes.saturating_sub(self.nodes.len())
    }

    /// Lower (or raise) the live-DOM node cap. A document already over a
    /// lowered cap is trimmed to the first `max_nodes` nodes in document
    /// order; listeners and form state are reset because the live DOM is
    /// rebuilt. Call this from the host policy before page script runs.
    pub fn set_max_nodes(&mut self, max_nodes: usize) {
        let max_nodes = max_nodes.max(1);
        if self.nodes.len() <= max_nodes {
            self.max_nodes = max_nodes;
            return;
        }
        let mut document = self.to_document();
        html::truncate_document(&mut document, max_nodes.saturating_sub(1));
        let mut rebuilt = Dom::new();
        rebuilt.max_nodes = max_nodes;
        rebuilt.add_html_children(DOCUMENT, &document.children);
        *self = rebuilt;
    }

    fn add_html_children(&mut self, parent: NodeId, nodes: &[HtmlNode]) {
        for node in nodes {
            if self.nodes.len() >= self.max_nodes {
                break;
            }
            match node {
                HtmlNode::Text(text) => {
                    let id = self.create_text(text);
                    self.attach_raw(parent, id, None);
                }
                HtmlNode::Element(element) => {
                    let id = self.create_element(&element.tag);
                    if let NodeKind::Element(dom_element) = &mut self.nodes[id].kind {
                        dom_element.attrs = element.attrs.clone();
                    }
                    self.attach_raw(parent, id, None);
                    self.add_html_children(id, &element.children);
                }
            }
        }
    }

    /// The style/layout work queued by mutations since the last `take_invalidation`.
    pub fn invalidation(&self) -> Invalidation {        self.invalidation
    }

    /// Consume the pending invalidation flags.
    pub fn take_invalidation(&mut self) -> Invalidation {
        std::mem::replace(&mut self.invalidation, Invalidation::NONE)
    }

    pub fn is_dirty(&self) -> bool {
        !self.invalidation.is_clean()
    }

    /// Monotonic mutation counter (0 until the first mutation).
    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The stored `(scrollLeft, scrollTop)` pixels for an element (0, 0 until set).
    pub fn scroll_offset(&self, node: NodeId) -> (i32, i32) {
        self.scroll_state.get(&node).copied().unwrap_or((0, 0))
    }

    /// Set an element's scroll offset, clamped to non-negative pixels. Layout
    /// clamps it again to the scrollable extent and ignores it unless the
    /// element is a scroll container. Invalidates layout when it changes.
    pub fn set_scroll_offset(&mut self, node: NodeId, left: i32, top: i32) -> (i32, i32) {
        if !self.is_element(node) {
            return self.scroll_offset(node);
        }
        let next = (left.max(0), top.max(0));
        if self.scroll_offset(node) != next {
            self.scroll_state.insert(node, next);
            self.invalidate_layout();
        }
        next
    }

    /// Start recording dispatched events so a host can forward engine-side
    /// focus/keyboard/input events to JS listeners without re-dispatching
    /// them through the Rust listener store (A4.3).
    pub fn begin_event_trace(&mut self) {
        self.event_trace = Some(Vec::new());
    }

    /// Stop recording and return the events dispatched since
    /// `begin_event_trace` in dispatch order.
    pub fn take_event_trace(&mut self) -> Vec<(NodeId, crate::events::Event)> {
        self.event_trace.take().unwrap_or_default()
    }

    pub fn is_tracing_events(&self) -> bool {
        self.event_trace.is_some()
    }

    /// Take the mutation records queued since the last call.
    pub fn take_mutations(&mut self) -> Vec<MutationRecord> {
        std::mem::take(&mut self.mutations)
    }

    /// The mutation records queued so far, without draining them.
    pub fn pending_mutations(&self) -> &[MutationRecord] {
        &self.mutations
    }

    pub fn record(&mut self, record: MutationRecord) {
        let matching: Vec<MutationObserverId> = self
            .observers
            .iter()
            .filter(|(_, observer)| self.observer_matches(observer, &record))
            .map(|(id, _)| *id)
            .collect();
        for id in matching {
            if let Some(observer) = self.observers.get_mut(&id) {
                let mut queued = record.clone();
                if queued.kind == MutationKind::Attributes && !observer.init.attribute_old_value {
                    queued.old_value = None;
                }
                if queued.kind == MutationKind::CharacterData
                    && !observer.init.character_data_old_value
                {
                    queued.old_value = None;
                }
                observer.pending.push(queued);
            }
        }
        self.mutations.push(record);
    }

    fn observer_matches(&self, observer: &MutationObserver, record: &MutationRecord) -> bool {
        let in_scope = if observer.target == record.target {
            true
        } else {
            observer.init.subtree && self.contains(observer.target, record.target)
        };
        if !in_scope {
            return false;
        }
        match record.kind {
            MutationKind::ChildList => observer.init.child_list,
            MutationKind::Attributes => {
                if !observer.init.attributes {
                    return false;
                }
                if let Some(filter) = &observer.init.attribute_filter {
                    match record.attribute_name.as_deref() {
                        Some(name) => filter.iter().any(|wanted| wanted == &name.to_ascii_lowercase()),
                        None => false,
                    }
                } else {
                    true
                }
            }
            MutationKind::CharacterData => observer.init.character_data,
        }
    }

    /// Observe mutations at `target` according to `init`.
    pub fn add_mutation_observer<F>(
        &mut self,
        target: NodeId,
        init: MutationObserverInit,
        callback: F,
    ) -> MutationObserverId
    where
        F: FnMut(&[MutationRecord], &mut Dom) + 'static,
    {
        let id = self.next_observer_id;
        self.next_observer_id += 1;
        let callback: ObserverCallback = Box::new(callback);
        self.observers.insert(
            id,
            MutationObserver {
                target,
                init,
                callback: Rc::new(RefCell::new(callback)),
                pending: Vec::new(),
            },
        );
        id
    }

    pub fn remove_mutation_observer(&mut self, id: MutationObserverId) {
        self.observers.remove(&id);
    }

    /// Drain the queued records of one observer without running its callback
    /// (the JS `MutationObserver.takeRecords()` shape).
    pub fn take_observer_records(&mut self, id: MutationObserverId) -> Vec<MutationRecord> {
        self.observers
            .get_mut(&id)
            .map(|observer| std::mem::take(&mut observer.pending))
            .unwrap_or_default()
    }

    /// The number of records currently queued for one observer.
    pub fn pending_observer_records(&self, id: MutationObserverId) -> usize {
        self.observers
            .get(&id)
            .map_or(0, |observer| observer.pending.len())
    }

    pub fn observer_count(&self) -> usize {
        self.observers.len()
    }

    /// Deliver queued records to every observer in one batch (the microtask
    /// checkpoint). Callbacks run with the pending batch already cleared, so
    /// mutations they make queue for the next flush. Returns the number of
    /// callbacks invoked.
    pub fn flush_mutation_observers(&mut self) -> usize {
        let batches: Vec<(MutationObserverId, Vec<MutationRecord>, Rc<RefCell<ObserverCallback>>)> = self
            .observers
            .iter_mut()
            .filter_map(|(id, observer)| {
                if observer.pending.is_empty() {
                    None
                } else {
                    Some((
                        *id,
                        std::mem::take(&mut observer.pending),
                        Rc::clone(&observer.callback),
                    ))
                }
            })
            .collect();
        let mut called = 0usize;
        for (id, records, callback) in batches {
            if !self.observers.contains_key(&id) {
                continue;
            }
            if let Ok(mut callback) = callback.try_borrow_mut() {
                (callback)(&records, self);
                called += 1;
            }
        }
        called
    }

    pub fn invalidate(&mut self, invalidation: Invalidation) {
        if invalidation.style {
            self.style_revision = self.style_revision.saturating_add(1);
        }
        self.invalidation.merge(invalidation);
        self.revision += 1;
    }

    /// The style-affecting mutation counter (text value updates that keep the
    /// element non-empty do not bump it).
    pub fn style_revision(&self) -> u64 {
        self.style_revision
    }

    pub fn invalidate_all(&mut self) {
        self.invalidate(Invalidation {
            style: true,
            layout: true,
        });
    }

    pub fn invalidate_layout(&mut self) {
        self.invalidate(Invalidation {
            style: false,
            layout: true,
        });
    }

    // ---- reads -----------------------------------------------------------

    pub fn len(&self) -> usize {
        self.nodes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.nodes.is_empty()
    }

    pub fn node(&self, id: NodeId) -> Option<&DomNode> {
        self.nodes.get(id)
    }

    pub fn parent(&self, id: NodeId) -> Option<NodeId> {
        self.nodes.get(id).and_then(|node| node.parent)
    }

    pub fn children(&self, id: NodeId) -> &[NodeId] {
        self.nodes
            .get(id)
            .map(|node| node.children.as_slice())
            .unwrap_or(&[])
    }

    pub fn element_children(&self, id: NodeId) -> Vec<NodeId> {
        self.children(id)
            .iter()
            .copied()
            .filter(|&child| self.is_element(child))
            .collect()
    }

    pub fn first_child(&self, id: NodeId) -> Option<NodeId> {
        self.children(id).first().copied()
    }

    pub fn last_child(&self, id: NodeId) -> Option<NodeId> {
        self.children(id).last().copied()
    }

    pub fn next_sibling(&self, id: NodeId) -> Option<NodeId> {
        let parent = self.parent(id)?;
        let siblings = self.children(parent);
        let index = siblings.iter().position(|&sibling| sibling == id)?;
        siblings.get(index + 1).copied()
    }

    pub fn previous_sibling(&self, id: NodeId) -> Option<NodeId> {
        let parent = self.parent(id)?;
        let siblings = self.children(parent);
        let index = siblings.iter().position(|&sibling| sibling == id)?;
        if index == 0 {
            None
        } else {
            Some(siblings[index - 1])
        }
    }

    pub fn next_element_sibling(&self, id: NodeId) -> Option<NodeId> {
        let mut sibling = self.next_sibling(id);
        while let Some(node) = sibling {
            if self.is_element(node) {
                return Some(node);
            }
            sibling = self.next_sibling(node);
        }
        None
    }

    pub fn previous_element_sibling(&self, id: NodeId) -> Option<NodeId> {
        let mut sibling = self.previous_sibling(id);
        while let Some(node) = sibling {
            if self.is_element(node) {
                return Some(node);
            }
            sibling = self.previous_sibling(node);
        }
        None
    }

    /// True when `node` is `ancestor` or one of its descendants.
    pub fn contains(&self, ancestor: NodeId, node: NodeId) -> bool {
        self.is_ancestor_of(ancestor, node)
    }

    /// The document's root `<html>` element (or the first element child).
    pub fn document_element(&self) -> Option<NodeId> {
        self.elements_by_tag_name("html").into_iter().next().or_else(|| {
            self.element_children(DOCUMENT).into_iter().next()
        })
    }

    pub fn head(&self) -> Option<NodeId> {
        self.elements_by_tag_name("head").into_iter().next()
    }

    pub fn body(&self) -> Option<NodeId> {
        self.elements_by_tag_name("body").into_iter().next()
    }

    /// Elements carrying every class name in `classes` (space-separated).
    pub fn get_elements_by_class_name(&self, classes: &str) -> Vec<NodeId> {
        let wanted: Vec<&str> = classes.split_whitespace().collect();
        if wanted.is_empty() {
            return Vec::new();
        }
        self.elements_by_tag_name("*")
            .into_iter()
            .filter(|&node| {
                self.nodes[node]
                    .element()
                    .map_or(false, |element| wanted.iter().all(|&name| element.has_class(name)))
            })
            .collect()
    }

    /// Elements whose `name` attribute equals `name`.
    pub fn get_elements_by_name(&self, name: &str) -> Vec<NodeId> {
        self.elements_by_tag_name("*")
            .into_iter()
            .filter(|&node| self.attr(node, "name") == Some(name))
            .collect()
    }

    pub fn kind(&self, id: NodeId) -> Option<&NodeKind> {
        self.nodes.get(id).map(|node| &node.kind)
    }

    pub fn tag(&self, id: NodeId) -> Option<&str> {
        self.nodes.get(id).and_then(|node| node.tag())
    }

    pub fn is_element(&self, id: NodeId) -> bool {
        self.nodes.get(id).map_or(false, |node| node.is_element())
    }

    pub fn attr<'a>(&'a self, id: NodeId, name: &str) -> Option<&'a str> {
        self.nodes
            .get(id)
            .and_then(|node| node.element())
            .and_then(|element| element.attr(name))
    }

    pub fn has_attr(&self, id: NodeId, name: &str) -> bool {
        self.attr(id, name).is_some()
    }

    /// The attributes of an element node in source order.
    pub fn attrs(&self, id: NodeId) -> &[(String, String)] {
        self.nodes
            .get(id)
            .and_then(|node| node.element())
            .map(|element| element.attrs.as_slice())
            .unwrap_or(&[])
    }

    /// Ancestors from the nearest parent up to the document root.
    pub fn ancestors(&self, id: NodeId) -> Vec<NodeId> {
        let mut out = Vec::new();
        let mut current = self.parent(id);
        while let Some(parent) = current {
            out.push(parent);
            current = self.parent(parent);
        }
        out
    }

    /// All descendant text, in document order.
    pub fn text_content(&self, id: NodeId) -> String {
        let mut out = String::new();
        self.collect_text(id, &mut out);
        out
    }

    fn collect_text(&self, id: NodeId, out: &mut String) {
        let Some(node) = self.nodes.get(id) else {
            return;
        };
        if let NodeKind::Text(text) = &node.kind {
            out.push_str(text);
            return;
        }
        for &child in &node.children {
            self.collect_text(child, out);
        }
    }

    /// All descendants in document order (excluding `id` itself).
    pub fn descendants(&self, id: NodeId) -> Vec<NodeId> {
        let mut out = Vec::new();
        self.collect_descendants(id, &mut out);
        out
    }

    fn collect_descendants(&self, id: NodeId, out: &mut Vec<NodeId>) {
        for &child in self.children(id) {
            out.push(child);
            self.collect_descendants(child, out);
        }
    }

    pub fn get_element_by_id(&self, wanted: &str) -> Option<NodeId> {
        let mut stack = vec![DOCUMENT];
        while let Some(id) = stack.pop() {
            if let Some(element) = self.nodes[id].element() {
                if element.id() == Some(wanted) {
                    return Some(id);
                }
            }
            let children = &self.nodes[id].children;
            // Reverse push keeps document order on the stack.
            for &child in children.iter().rev() {
                stack.push(child);
            }
        }
        None
    }

    pub fn elements_by_tag_name(&self, tag: &str) -> Vec<NodeId> {
        let wanted = tag.to_ascii_lowercase();
        let mut out = Vec::new();
        let mut stack = vec![DOCUMENT];
        while let Some(id) = stack.pop() {
            if let Some(element) = self.nodes[id].element() {
                if wanted == "*" || element.tag == wanted {
                    out.push(id);
                }
            }
            let children = &self.nodes[id].children;
            for &child in children.iter().rev() {
                stack.push(child);
            }
        }
        out
    }

    pub fn query_selector(&self, selector: &str) -> Option<NodeId> {
        let parsed = Selector::parse(selector)?;
        let mut stack = vec![DOCUMENT];
        while let Some(id) = stack.pop() {
            if self.matches_selector(id, &parsed) {
                return Some(id);
            }
            let children = &self.nodes[id].children;
            for &child in children.iter().rev() {
                stack.push(child);
            }
        }
        None
    }

    pub fn query_selector_all(&self, selector: &str) -> Vec<NodeId> {
        let Some(parsed) = Selector::parse(selector) else {
            return Vec::new();
        };
        let mut out = Vec::new();
        let mut stack = vec![DOCUMENT];
        while let Some(id) = stack.pop() {
            if self.matches_selector(id, &parsed) {
                out.push(id);
            }
            let children = &self.nodes[id].children;
            for &child in children.iter().rev() {
                stack.push(child);
            }
        }
        out
    }

    pub fn matches(&self, id: NodeId, selector: &str) -> bool {
        let Some(parsed) = compile_selector(selector) else {
            return false;
        };
        self.matches_selector(id, &parsed)
    }

    /// Match a node against an already-compiled selector without re-parsing.
    pub fn matches_compiled(&self, id: NodeId, selector: &Selector) -> bool {
        self.matches_selector(id, selector)
    }

    /// Nearest inclusive element ancestor of `id` matching `selector`,
    /// compiling the selector once for the whole walk (job 00001138).
    pub fn closest_matching(&self, id: NodeId, selector: &str) -> Option<NodeId> {
        let parsed = compile_selector(selector)?;
        let mut current = Some(id);
        while let Some(node) = current {
            if self.is_element(node) && self.matches_selector(node, &parsed) {
                return Some(node);
            }
            current = self.parent(node);
        }
        None
    }

    fn matches_selector(&self, id: NodeId, selector: &Selector) -> bool {
        if selector.parts.is_empty() || selector.combinators.len() + 1 != selector.parts.len() {
            return false;
        }
        self.match_selector_part(id, selector, selector.parts.len() - 1)
    }

    fn match_selector_part(&self, node: NodeId, selector: &Selector, part_index: usize) -> bool {
        if node >= self.nodes.len() || !self.is_element(node) {
            return false;
        }
        let target = DomTarget { dom: self, node };
        if !selector.parts[part_index].matches(&target) {
            return false;
        }
        if part_index == 0 {
            return true;
        }
        match selector.combinators[part_index - 1] {
            crate::css::Combinator::Descendant => self
                .ancestors(node)
                .into_iter()
                .any(|ancestor| self.match_selector_part(ancestor, selector, part_index - 1)),
            crate::css::Combinator::Child => self
                .parent(node)
                .map_or(false, |parent| self.match_selector_part(parent, selector, part_index - 1)),
            crate::css::Combinator::AdjacentSibling => self
                .previous_element_sibling(node)
                .map_or(false, |sibling| {
                    self.match_selector_part(sibling, selector, part_index - 1)
                }),
            crate::css::Combinator::GeneralSibling => {
                let mut sibling = self.previous_element_sibling(node);
                while let Some(previous) = sibling {
                    if self.match_selector_part(previous, selector, part_index - 1) {
                        return true;
                    }
                    sibling = self.previous_element_sibling(previous);
                }
                false
            }
        }
    }

    /// The CSS text inside `<style>` elements, in document order.
    pub fn style_text(&self) -> String {
        let mut out = String::new();
        self.collect_style_text(DOCUMENT, &mut out);
        out
    }

    fn collect_style_text(&self, id: NodeId, out: &mut String) {
        for &child in self.children(id) {
            if let Some(element) = self.nodes[child].element() {
                if element.tag == "style" {
                    out.push_str(&self.text_content(child));
                    out.push('\n');
                } else {
                    self.collect_style_text(child, out);
                }
            }
        }
    }

    // ---- serialization, cloning and fragment insertion -------------------

    /// Serialize the children of `node` as HTML.
    pub fn inner_html(&self, node: NodeId) -> String {
        let mut out = String::new();
        for &child in self.children(node) {
            self.write_html(child, &mut out);
        }
        out
    }

    /// Serialize `node` itself as HTML.
    pub fn outer_html(&self, node: NodeId) -> String {
        let mut out = String::new();
        self.write_html(node, &mut out);
        out
    }

    fn write_html(&self, node: NodeId, out: &mut String) {
        let Some(dom_node) = self.nodes.get(node) else {
            return;
        };
        match &dom_node.kind {
            NodeKind::Document => {
                for &child in &dom_node.children {
                    self.write_html(child, out);
                }
            }
            NodeKind::Text(text) => escape_text(text, out),
            NodeKind::Comment(text) => {
                out.push_str("<!--");
                out.push_str(text);
                out.push_str("-->");
            }
            NodeKind::Element(element) => {
                out.push('<');
                out.push_str(&element.tag);
                for (name, value) in &element.attrs {
                    out.push(' ');
                    out.push_str(name);
                    out.push_str("=\"");
                    escape_attr(value, out);
                    out.push('"');
                }
                out.push('>');
                if html::is_void_tag(&element.tag) {
                    return;
                }
                for &child in &dom_node.children {
                    self.write_html(child, out);
                }
                out.push_str("</");
                out.push_str(&element.tag);
                out.push('>');
            }
        }
    }

    /// Replace `node`'s children with an HTML fragment.
    pub fn set_inner_html(&mut self, node: NodeId, html_text: &str) -> Result<(), DomError> {
        self.check_parent(node)?;
        let remaining = self.remaining_nodes();
        let document = html::parse_with_limit(html_text, remaining.saturating_add(1));
        if html::count_nodes(&document.children) > remaining {
            return Err(DomError::new("DOM node limit reached"));
        }
        let removed: Vec<NodeId> = self.nodes[node].children.drain(..).collect();
        for &child in &removed {
            self.nodes[child].parent = None;
        }
        self.add_html_children(node, &document.children);
        let added: Vec<NodeId> = self.nodes[node].children.clone();
        self.record(MutationRecord {
            kind: MutationKind::ChildList,
            target: node,
            added,
            removed,
            attribute_name: None,
            old_value: None,
        });
        self.invalidate_all();
        Ok(())
    }

    /// Insert an HTML fragment relative to `node` (`insertAdjacentHTML`):
    /// `beforebegin`/`afterend` insert into the parent beside `node`,
    /// `afterbegin`/`beforeend` insert into `node` itself. Returns the inserted
    /// top-level node ids.
    pub fn insert_adjacent_html(
        &mut self,
        node: NodeId,
        position: &str,
        html_text: &str,
    ) -> Result<Vec<NodeId>, DomError> {
        let position = position.to_ascii_lowercase();
        if node >= self.nodes.len() {
            return Err(DomError::new("unknown node"));
        }
        let (parent, reference) = match position.as_str() {
            "beforebegin" => {
                let parent = self
                    .parent(node)
                    .ok_or_else(|| DomError::new("no parent for beforebegin"))?;
                self.check_parent(parent)?;
                (parent, Some(node))
            }
            "afterend" => {
                let parent = self
                    .parent(node)
                    .ok_or_else(|| DomError::new("no parent for afterend"))?;
                self.check_parent(parent)?;
                (parent, self.next_sibling(node))
            }
            "afterbegin" => {
                self.check_parent(node)?;
                (node, self.first_child(node))
            }
            "beforeend" => {
                self.check_parent(node)?;
                (node, None)
            }
            _ => return Err(DomError::new("unknown insertion position")),
        };
        let remaining = self.remaining_nodes();
        if remaining == 0 {
            return Err(DomError::new("DOM node limit reached"));
        }
        let document = html::parse_with_limit(html_text, remaining);
        if html::count_nodes(&document.children).saturating_add(1) > remaining {
            return Err(DomError::new("DOM node limit reached"));
        }
        let holder = self.create_element("#fragment");
        self.add_html_children(holder, &document.children);
        let inserted: Vec<NodeId> = self.nodes[holder].children.clone();
        for &child in &inserted {
            self.insert_before(parent, child, reference)?;
        }
        Ok(inserted)
    }

    /// Copy a node (deep when `deep` is true) as a detached node.
    pub fn clone_node(&mut self, node: NodeId, deep: bool) -> Result<NodeId, DomError> {
        let Some(dom_node) = self.nodes.get(node) else {
            return Err(DomError::new("unknown node"));
        };
        let kind = dom_node.kind.clone();
        let children = if deep { dom_node.children.clone() } else { Vec::new() };
        let needed = if deep { self.subtree_size(node) } else { 1 };
        if self.nodes.len().saturating_add(needed) > self.max_nodes {
            return Err(DomError::new("DOM node limit reached"));
        }
        let clone = match kind {
            NodeKind::Document => return Err(DomError::new("the document root cannot be cloned")),
            NodeKind::Text(text) => self.create_text(&text),
            NodeKind::Comment(text) => self.create_comment(&text),
            NodeKind::Element(element) => {
                let id = self.create_element(&element.tag);
                if let NodeKind::Element(new_element) = &mut self.nodes[id].kind {
                    new_element.attrs = element.attrs;
                }
                id
            }
        };
        for child in children {
            let cloned_child = self.clone_node(child, true)?;
            self.attach_raw(clone, cloned_child, None);
        }
        Ok(clone)
    }

    // ---- construction and mutation --------------------------------------

    fn subtree_size(&self, node: NodeId) -> usize {
        let Some(dom_node) = self.nodes.get(node) else {
            return 0;
        };
        1 + dom_node
            .children
            .iter()
            .map(|&child| self.subtree_size(child))
            .sum::<usize>()
    }

    pub fn create_element(&mut self, tag: &str) -> NodeId {
        let id = self.nodes.len();
        self.nodes.push(DomNode {
            parent: None,
            children: Vec::new(),
            kind: NodeKind::Element(DomElement::new(tag)),
        });
        id
    }

    /// Create an element under the page's node cap.
    pub fn try_create_element(&mut self, tag: &str) -> Result<NodeId, DomError> {
        if self.at_node_limit() {
            return Err(DomError::new("DOM node limit reached"));
        }
        Ok(self.create_element(tag))
    }

    pub fn create_text(&mut self, text: &str) -> NodeId {
        let id = self.nodes.len();
        self.nodes.push(DomNode {
            parent: None,
            children: Vec::new(),
            kind: NodeKind::Text(text.to_string()),
        });
        id
    }

    pub fn try_create_text(&mut self, text: &str) -> Result<NodeId, DomError> {
        if self.at_node_limit() {
            return Err(DomError::new("DOM node limit reached"));
        }
        Ok(self.create_text(text))
    }

    pub fn create_comment(&mut self, text: &str) -> NodeId {
        let id = self.nodes.len();
        self.nodes.push(DomNode {
            parent: None,
            children: Vec::new(),
            kind: NodeKind::Comment(text.to_string()),
        });
        id
    }

    pub fn try_create_comment(&mut self, text: &str) -> Result<NodeId, DomError> {
        if self.at_node_limit() {
            return Err(DomError::new("DOM node limit reached"));
        }
        Ok(self.create_comment(text))
    }

    /// Append `child` to `parent` (detaching it from any previous parent).
    pub fn append_child(&mut self, parent: NodeId, child: NodeId) -> Result<NodeId, DomError> {
        self.insert_before(parent, child, None)?;
        Ok(child)
    }

    /// Insert `child` into `parent` before `reference` (or append when `None`).
    pub fn insert_before(
        &mut self,
        parent: NodeId,
        child: NodeId,
        reference: Option<NodeId>,
    ) -> Result<NodeId, DomError> {
        self.check_parent(parent)?;
        if child >= self.nodes.len() {
            return Err(DomError::new("unknown child node"));
        }
        if child == DOCUMENT {
            return Err(DomError::new("the document root cannot be moved"));
        }
        if child == parent || self.is_ancestor_of(child, parent) {
            return Err(DomError::new("cannot insert a node into itself or its descendant"));
        }
        if let Some(reference) = reference {
            if reference >= self.nodes.len() || self.parent(reference) != Some(parent) {
                return Err(DomError::new("reference node is not a child of the parent"));
            }
            if reference == child {
                return Ok(child);
            }
        }
        let existing_parent = self.nodes[child].parent;
        if let Some(old_parent) = existing_parent {
            self.detach_raw(child);
            if old_parent != parent {
                self.record(MutationRecord {
                    kind: MutationKind::ChildList,
                    target: old_parent,
                    added: Vec::new(),
                    removed: vec![child],
                    attribute_name: None,
                    old_value: None,
                });
            }
        }
        let index = match reference {
            Some(reference) => self.nodes[parent]
                .children
                .iter()
                .position(|&sibling| sibling == reference),
            None => None,
        };
        self.attach_raw(parent, child, index);
        self.record(MutationRecord {
            kind: MutationKind::ChildList,
            target: parent,
            added: vec![child],
            removed: Vec::new(),
            attribute_name: None,
            old_value: None,
        });
        self.invalidate_all();
        Ok(child)
    }

    pub fn replace_child(
        &mut self,
        parent: NodeId,
        new_child: NodeId,
        old_child: NodeId,
    ) -> Result<NodeId, DomError> {
        self.check_parent(parent)?;
        if new_child == old_child {
            return if self.parent(old_child) == Some(parent) {
                Ok(new_child)
            } else {
                Err(DomError::new("old child is not a child of the parent"))
            };
        }
        if new_child >= self.nodes.len() {
            return Err(DomError::new("unknown child node"));
        }
        if new_child == DOCUMENT || new_child == parent || self.is_ancestor_of(new_child, parent) {
            return Err(DomError::new("invalid child for replacement"));
        }
        if self.parent(old_child) != Some(parent) {
            return Err(DomError::new("old child is not a child of the parent"));
        }
        let previous_parent = self.nodes[new_child].parent;
        if previous_parent.is_some() {
            self.detach_raw(new_child);
            if let Some(previous_parent) = previous_parent {
                if previous_parent != parent {
                    self.record(MutationRecord {
                        kind: MutationKind::ChildList,
                        target: previous_parent,
                        added: Vec::new(),
                        removed: vec![new_child],
                        attribute_name: None,
                        old_value: None,
                    });
                }
            }
        }
        let index = self.nodes[parent]
            .children
            .iter()
            .position(|&sibling| sibling == old_child)
            .unwrap();
        self.nodes[parent].children.remove(index);
        self.nodes[old_child].parent = None;
        let index = index.min(self.nodes[parent].children.len());
        self.attach_raw(parent, new_child, Some(index));
        self.record(MutationRecord {
            kind: MutationKind::ChildList,
            target: parent,
            added: vec![new_child],
            removed: vec![old_child],
            attribute_name: None,
            old_value: None,
        });
        self.invalidate_all();
        Ok(new_child)
    }

    pub fn remove_child(&mut self, parent: NodeId, child: NodeId) -> Result<NodeId, DomError> {
        let Some(index) = self.nodes[parent]
            .children
            .iter()
            .position(|&sibling| sibling == child)
        else {
            return Err(DomError::new("node is not a child of the parent"));
        };
        self.nodes[parent].children.remove(index);
        self.nodes[child].parent = None;
        self.record(MutationRecord {
            kind: MutationKind::ChildList,
            target: parent,
            added: Vec::new(),
            removed: vec![child],
            attribute_name: None,
            old_value: None,
        });
        self.invalidate_all();
        Ok(child)
    }

    pub fn remove_node(&mut self, node: NodeId) -> Result<NodeId, DomError> {
        if let Some(parent) = self.parent(node) {
            self.remove_child(parent, node)
        } else {
            Ok(node)
        }
    }

    pub fn set_attribute(
        &mut self,
        node: NodeId,
        name: &str,
        value: &str,
    ) -> Result<(), DomError> {
        let name = name.to_ascii_lowercase();
        let old_value = self.attr(node, &name).map(|value| value.to_string());
        {
            let Some(dom_node) = self.nodes.get_mut(node) else {
                return Err(DomError::new("unknown node"));
            };
            let NodeKind::Element(element) = &mut dom_node.kind else {
                return Err(DomError::new("attributes require an element"));
            };
            if let Some(slot) = element.attrs.iter_mut().find(|(key, _)| *key == name) {
                slot.1 = value.to_string();
            } else {
                element.attrs.push((name.clone(), value.to_string()));
            }
        }
        self.record(MutationRecord {
            kind: MutationKind::Attributes,
            target: node,
            added: Vec::new(),
            removed: Vec::new(),
            attribute_name: Some(name),
            old_value,
        });
        self.invalidate_all();
        Ok(())
    }

    pub fn remove_attribute(&mut self, node: NodeId, name: &str) -> Result<(), DomError> {
        let name = name.to_ascii_lowercase();
        let old_value = self.attr(node, &name).map(|value| value.to_string());
        {
            let Some(dom_node) = self.nodes.get_mut(node) else {
                return Err(DomError::new("unknown node"));
            };
            let NodeKind::Element(element) = &mut dom_node.kind else {
                return Err(DomError::new("attributes require an element"));
            };
            element.attrs.retain(|(key, _)| *key != name);
        }
        self.record(MutationRecord {
            kind: MutationKind::Attributes,
            target: node,
            added: Vec::new(),
            removed: Vec::new(),
            attribute_name: Some(name),
            old_value,
        });
        self.invalidate_all();
        Ok(())
    }

    /// Replace the node's children with a single text node (or none for empty).
    pub fn set_text_content(&mut self, node: NodeId, text: &str) -> Result<(), DomError> {
        if node >= self.nodes.len() {
            return Err(DomError::new("unknown node"));
        }
        // A `<style>` element's text IS the stylesheet and a `<textarea>`'s
        // text is its baked value: rewriting either (even non-empty to
        // non-empty) changes selector results, so the text-only fast path
        // below must not skip the style invalidation hosts use to re-parse.
        let style_sensitive = matches!(self.tag(node), Some("style" | "textarea"))
            || self.nodes[node]
                .parent
                .and_then(|parent| self.tag(parent))
                .map_or(false, |tag| tag == "style" || tag == "textarea");
        let old_text = match &mut self.nodes[node].kind {
            NodeKind::Text(existing) => {
                let old = existing.clone();
                *existing = text.to_string();
                Some(old)
            }
            _ => None,
        };
        if let Some(old_value) = old_text {
            // Non-empty to non-empty keeps every selector result (`:empty`
            // included) the same; only layout/paint need to run.
            let style_changed = style_sensitive || old_value.is_empty() != text.is_empty();
            self.record(MutationRecord {
                kind: MutationKind::CharacterData,
                target: node,
                added: Vec::new(),
                removed: Vec::new(),
                attribute_name: None,
                old_value: Some(old_value),
            });
            if style_changed {
                self.invalidate_all();
            } else {
                self.invalidate_layout();
            }
            return Ok(());
        }
        let old_single_text = {
            let children = &self.nodes[node].children;
            children.len() == 1
                && matches!(&self.nodes[children[0]].kind, NodeKind::Text(existing) if !existing.is_empty())
                && !text.is_empty()
        };
        let old: Vec<NodeId> = self.nodes[node].children.drain(..).collect();
        for &child in &old {
            self.nodes[child].parent = None;
        }
        let mut added = Vec::new();
        if !text.is_empty() {
            let text_node = self.create_text(text);
            self.attach_raw(node, text_node, None);
            added.push(text_node);
        }
        self.record(MutationRecord {
            kind: MutationKind::ChildList,
            target: node,
            added,
            removed: old,
            attribute_name: None,
            old_value: None,
        });
        if old_single_text && !style_sensitive {
            self.invalidate_layout();
        } else {
            self.invalidate_all();
        }
        Ok(())
    }

    /// Whether `document.designMode` makes the page body editable.
    pub fn design_mode(&self) -> bool {
        self.design_mode
    }

    /// Turn document-wide editing (`designMode: on`) on or off.
    pub fn set_design_mode(&mut self, on: bool) {
        if self.design_mode != on {
            self.design_mode = on;
            self.invalidate_all();
        }
    }

    /// Whether the page's browsing context currently has focus.
    pub fn has_focus(&self) -> bool {
        self.focused
    }

    /// Set the page focus state (`document.hasFocus()`).
    pub fn set_focus(&mut self, focused: bool) {
        self.focused = focused;
    }

    /// The `nodeValue` of a text or comment node; `None` for other nodes.
    pub fn node_value(&self, node: NodeId) -> Option<String> {
        match self.kind(node) {
            Some(NodeKind::Text(text)) | Some(NodeKind::Comment(text)) => Some(text.clone()),
            _ => None,
        }
    }

    /// Set a text or comment node's value; other node kinds ignore the setter.
    pub fn set_node_value(&mut self, node: NodeId, value: &str) -> Result<(), DomError> {
        match self.kind(node) {
            Some(NodeKind::Text(_)) | Some(NodeKind::Comment(_)) => {
                self.set_text_content(node, value)
            }
            _ => Ok(()),
        }
    }

    fn attrs_equal(&self, a: &[(String, String)], b: &[(String, String)]) -> bool {
        a.len() == b.len()
            && a.iter()
                .all(|(key, value)| b.iter().any(|(k, v)| k == key && v == value))
    }

    /// Structural equality: same kind, tag, attributes and children.
    pub fn is_equal_node(&self, a: NodeId, b: NodeId) -> bool {
        if a == b {
            return true;
        }
        match (self.kind(a), self.kind(b)) {
            (Some(NodeKind::Text(x)), Some(NodeKind::Text(y))) => x == y,
            (Some(NodeKind::Comment(x)), Some(NodeKind::Comment(y))) => x == y,
            (Some(NodeKind::Element(x)), Some(NodeKind::Element(y))) => {
                x.tag == y.tag
                    && self.attrs_equal(&x.attrs, &y.attrs)
                    && {
                        let ca = self.children(a);
                        let cb = self.children(b);
                        ca.len() == cb.len()
                            && ca.iter().zip(cb.iter())
                                .all(|(&left, &right)| self.is_equal_node(left, right))
                    }
            }
            (Some(NodeKind::Document), Some(NodeKind::Document)) => {
                let ca = self.children(a);
                let cb = self.children(b);
                ca.len() == cb.len()
                    && ca
                        .iter()
                        .zip(cb.iter())
                        .all(|(&left, &right)| self.is_equal_node(left, right))
            }
            _ => false,
        }
    }

    fn root_of(&self, mut node: NodeId) -> NodeId {
        while let Some(parent) = self.parent(node) {
            node = parent;
        }
        node
    }

    fn child_index(&self, parent: NodeId, child: NodeId) -> Option<usize> {
        self.children(parent)
            .iter()
            .position(|&id| id == child)
    }

    /// The DOM `compareDocumentPosition` bitmask: disconnected (1), preceding
    /// (2), following (4), contains (8) and contained by (16).
    pub fn compare_document_position(&self, a: NodeId, b: NodeId) -> u16 {
        const DISCONNECTED: u16 = 1;
        const PRECEDING: u16 = 2;
        const FOLLOWING: u16 = 4;
        const CONTAINS: u16 = 8;
        const CONTAINED_BY: u16 = 16;
        if a == b {
            return 0;
        }
        if a >= self.len() || b >= self.len() {
            return DISCONNECTED;
        }
        if self.root_of(a) != self.root_of(b) {
            return DISCONNECTED;
        }
        if self.contains(a, b) {
            return CONTAINED_BY | FOLLOWING;
        }
        if self.contains(b, a) {
            return CONTAINS | PRECEDING;
        }
        let path = |mut node: NodeId| {
            let mut path = vec![node];
            while let Some(parent) = self.parent(node) {
                path.push(parent);
                node = parent;
            }
            path.reverse();
            path
        };
        let pa = path(a);
        let pb = path(b);
        for (left, right) in pa.iter().zip(pb.iter()) {
            if left != right {
                let parent = self.parent(*left).unwrap_or(DOCUMENT);
                let ia = self.child_index(parent, *left).unwrap_or(0);
                let ib = self.child_index(parent, *right).unwrap_or(0);
                return if ib < ia { PRECEDING } else { FOLLOWING };
            }
        }
        FOLLOWING
    }

    /// Merge adjacent text nodes and remove empty ones under `node`; returns
    /// the number of nodes merged or removed.
    pub fn normalize(&mut self, node: NodeId) -> usize {
        if node >= self.len() {
            return 0;
        }
        let mut merges = 0usize;
        let children = self.children(node).to_vec();
        let mut previous_text: Option<NodeId> = None;
        for child in children {
            match self.kind(child).cloned() {
                Some(NodeKind::Text(text)) => {
                    if text.is_empty() {
                        if self.remove_child(node, child).is_ok() {
                            merges += 1;
                        }
                        continue;
                    }
                    if let Some(prev) = previous_text {
                        let combined = format!("{}{}", self.text_content(prev), text);
                        let _ = self.set_text_content(prev, &combined);
                        if self.remove_child(node, child).is_ok() {
                            merges += 1;
                        }
                    } else {
                        previous_text = Some(child);
                    }
                }
                Some(NodeKind::Element(_)) => {
                    previous_text = None;
                    merges += self.normalize(child);
                }
                _ => {
                    previous_text = None;
                }
            }
        }
        merges
    }

    // ---- conversion back to the parser tree for layout/paint -------------

    /// A snapshot of the live tree in the parser's immutable shape.
    pub fn to_document(&self) -> Document {
        Document {
            children: self.to_html_children(DOCUMENT),
        }
    }

    fn to_html_children(&self, id: NodeId) -> Vec<HtmlNode> {
        let mut out = Vec::new();
        for &child in self.children(id) {
            match &self.nodes[child].kind {
                NodeKind::Element(dom_element) => {
                    let mut element = Element::new(&dom_element.tag);
                    element.attrs = dom_element.attrs.clone();
                    element.children = self.to_html_children(child);
                    let (scroll_left, scroll_top) = self.scroll_offset(child);
                    element.scroll_left = scroll_left;
                    element.scroll_top = scroll_top;
                    element.dom_node = child as u64;
                    self.bake_control_state(child, &mut element);
                    // Live focus/selection markers for the layout snapshot:
                    // `:focus-visible`/`:focus-within` matching, the UA focus
                    // ring and the caret read these, keyed to the live DOM.
                    if self.active_element == Some(child) {
                        set_snapshot_attr(&mut element, "data-jawnos-live-focus", Some(""));
                        if self.is_text_editable(child) {
                            if let Some(selection) = self.selection(child) {
                                set_snapshot_attr(
                                    &mut element,
                                    "data-jawnos-live-caret",
                                    Some(&selection.start.to_string()),
                                );
                            }
                        }
                    } else if let Some(active) = self.active_element {
                        if self.ancestors(active).iter().any(|&ancestor| ancestor == child) {
                            set_snapshot_attr(
                                &mut element,
                                "data-jawnos-live-focus-within",
                                Some(""),
                            );
                        }
                    }
                    out.push(HtmlNode::Element(element));
                }
                NodeKind::Text(text) => out.push(HtmlNode::Text(text.clone())),
                NodeKind::Comment(_) | NodeKind::Document => {}
            }
        }
        out
    }

    /// Fold live form state into a layout snapshot: input values/checked,
    /// textarea text and the selected `<option>` reflect edits made through
    /// `set_value`/`set_checked`/`click`.
    fn bake_control_state(&self, node: NodeId, element: &mut Element) {
        match element.tag.as_str() {
            "input" => {
                let kind = self.input_type(node);
                let Some(state) = self.form_state.get(&node) else {
                    return;
                };
                if matches!(kind.as_str(), "checkbox" | "radio") {
                    if let Some(checked) = state.checked {
                        set_snapshot_attr(element, "checked", if checked { Some("") } else { None });
                    }
                }
                if let Some(value) = &state.value {
                    set_snapshot_attr(element, "value", Some(value));
                }
                if kind == "file" {
                    if let Some(files) = &state.files {
                        let value = files.join(", ");
                        set_snapshot_attr(element, "value", Some(&value));
                    }
                }
            }
            "textarea" => {
                if let Some(state) = self.form_state.get(&node) {
                    if let Some(value) = &state.value {
                        element.children = vec![HtmlNode::Text(value.clone())];
                    }
                }
            }
            "select" => {
                if let Some(state) = self.form_state.get(&node) {
                    if let Some(values) = &state.values {
                        apply_selected_values(element, values);
                    } else if let Some(value) = &state.value {
                        apply_selected_values(element, std::slice::from_ref(value));
                    }
                }
            }
            _ => {}
        }
    }

    // ---- internals -------------------------------------------------------

    fn check_parent(&self, parent: NodeId) -> Result<(), DomError> {
        match self.nodes.get(parent).map(|node| &node.kind) {
            Some(NodeKind::Document) | Some(NodeKind::Element(_)) => Ok(()),
            Some(_) => Err(DomError::new("a text or comment node cannot have children")),
            None => Err(DomError::new("unknown parent node")),
        }
    }

    fn is_ancestor_of(&self, ancestor: NodeId, mut node: NodeId) -> bool {
        loop {
            if node == ancestor {
                return true;
            }
            match self.parent(node) {
                Some(parent) => node = parent,
                None => return false,
            }
        }
    }

    fn attach_raw(&mut self, parent: NodeId, child: NodeId, index: Option<usize>) {
        let position = index
            .map(|index| index.min(self.nodes[parent].children.len()))
            .unwrap_or(self.nodes[parent].children.len());
        self.nodes[parent].children.insert(position, child);
        self.nodes[child].parent = Some(parent);
    }

    fn detach_raw(&mut self, child: NodeId) {
        if let Some(parent) = self.nodes[child].parent {
            if let Some(position) = self.nodes[parent]
                .children
                .iter()
                .position(|&sibling| sibling == child)
            {
                self.nodes[parent].children.remove(position);
            }
        }
        self.nodes[child].parent = None;
    }
}

/// A live DOM node viewed through the selector matching trait.
struct DomTarget<'a> {
    dom: &'a Dom,
    node: NodeId,
}

impl SelectorTarget for DomTarget<'_> {
    fn tag_name(&self) -> &str {
        self.dom.tag(self.node).unwrap_or("")
    }

    fn element_id(&self) -> Option<&str> {
        self.dom.attr(self.node, "id")
    }

    fn has_name_class(&self, class: &str) -> bool {
        self.dom
            .nodes
            .get(self.node)
            .and_then(|dom_node| dom_node.element())
            .map_or(false, |element| element.has_class(class))
    }

    fn attribute(&self, name: &str) -> Option<&str> {
        self.dom.attr(self.node, name)
    }

    fn is_checked(&self) -> bool {
        match self.dom.tag(self.node) {
            Some("input") => {
                let kind = self.dom.input_type(self.node);
                (kind == "checkbox" || kind == "radio") && self.dom.checked(self.node)
            }
            Some("option") => self.dom.has_attr(self.node, "selected"),
            _ => false,
        }
    }

    fn is_disabled(&self) -> bool {
        self.dom.is_disabled(self.node)
    }

    fn is_first_child(&self) -> bool {
        self.dom.parent(self.node).map_or(false, |parent| {
            self.dom.element_children(parent).first() == Some(&self.node)
        })
    }

    fn is_last_child(&self) -> bool {
        self.dom.parent(self.node).map_or(false, |parent| {
            self.dom.element_children(parent).last() == Some(&self.node)
        })
    }

    fn is_root(&self) -> bool {
        self.dom.document_element() == Some(self.node)
    }

    fn child_position(&self) -> Option<(usize, usize)> {
        let parent = self.dom.parent(self.node)?;
        let siblings = self.dom.element_children(parent);
        let index = siblings.iter().position(|&id| id == self.node)?;
        Some((index + 1, siblings.len()))
    }

    fn type_position(&self) -> Option<(usize, usize)> {
        let parent = self.dom.parent(self.node)?;
        let tag = self.dom.tag(self.node)?;
        let siblings: Vec<NodeId> = self
            .dom
            .element_children(parent)
            .into_iter()
            .filter(|&id| self.dom.tag(id) == Some(tag))
            .collect();
        let index = siblings.iter().position(|&id| id == self.node)?;
        Some((index + 1, siblings.len()))
    }

    fn language(&self) -> Option<String> {
        for id in std::iter::once(self.node).chain(self.dom.ancestors(self.node)) {
            if let Some(lang) = self.dom.attr(id, "lang") {
                return Some(lang.to_string());
            }
        }
        None
    }

    fn is_empty(&self) -> bool {
        self.dom.children(self.node).iter().all(|&child| {
            matches!(self.dom.kind(child), Some(NodeKind::Comment(_)))
        })
    }

    fn is_focused(&self) -> bool {
        self.dom.active_element() == Some(self.node)
    }

    fn validity(&self) -> Option<bool> {
        if self.dom.tag(self.node) == Some("form") {
            self.dom.form_validity(self.node)
        } else {
            self.dom.control_validity(self.node)
        }
    }

    fn is_required(&self) -> bool {
        matches!(
            self.dom.tag(self.node),
            Some("input" | "select" | "textarea")
        ) && self.dom.has_attr(self.node, "required")
    }

    fn is_optional(&self) -> bool {
        matches!(
            self.dom.tag(self.node),
            Some("input" | "select" | "textarea")
        ) && !self.dom.has_attr(self.node, "required")
    }

    fn is_read_write(&self) -> bool {
        self.dom.is_text_editable(self.node) || self.dom.contenteditable_host(self.node).is_some()
    }

    fn is_enabled(&self) -> bool {
        matches!(
            self.dom.tag(self.node),
            Some("input" | "button" | "select" | "textarea" | "option" | "optgroup" | "fieldset")
        ) && !self.dom.is_disabled(self.node)
    }

    fn range_status(&self) -> Option<bool> {
        self.dom.range_status(self.node)
    }

    fn is_focus_within(&self) -> bool {
        let Some(focused) = self.dom.active_element() else {
            return false;
        };
        std::iter::once(focused)
            .chain(self.dom.ancestors(focused))
            .any(|id| id == self.node)
    }

    fn is_placeholder_shown(&self) -> bool {
        if !matches!(self.dom.tag(self.node), Some("input" | "textarea")) {
            return false;
        }
        self.dom.has_attr(self.node, "placeholder")
            && self
                .dom
                .value(self.node)
                .map_or(true, |value| value.is_empty())
    }

    fn has_descendant_matching(&self, compound: &CompoundSelector, direct_child: bool) -> bool {
        if direct_child {
            return self.dom.element_children(self.node).into_iter().any(|child| {
                compound.matches(&DomTarget {
                    dom: self.dom,
                    node: child,
                })
            });
        }
        let mut stack: Vec<NodeId> = self.dom.children(self.node).to_vec();
        while let Some(node) = stack.pop() {
            if self.dom.is_element(node)
                && compound.matches(&DomTarget {
                    dom: self.dom,
                    node,
                })
            {
                return true;
            }
            stack.extend_from_slice(self.dom.children(node));
        }
        false
    }

    fn has_sibling_matching(&self, compound: &CompoundSelector, following: bool) -> bool {
        let Some(parent) = self.dom.parent(self.node) else {
            return false;
        };
        let siblings = self.dom.element_children(parent);
        let Some(position) = siblings.iter().position(|&id| id == self.node) else {
            return false;
        };
        let matches = |id: NodeId| {
            compound.matches(&DomTarget {
                dom: self.dom,
                node: id,
            })
        };
        if following {
            siblings[position + 1..].iter().any(|&id| matches(id))
        } else {
            siblings.get(position + 1).map_or(false, |&id| matches(id))
        }
    }
}

fn escape_text(text: &str, out: &mut String) {
    for ch in text.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            _ => out.push(ch),
        }
    }
}

fn escape_attr(value: &str, out: &mut String) {
    for ch in value.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '"' => out.push_str("&quot;"),
            _ => out.push(ch),
        }
    }
}

fn set_snapshot_attr(element: &mut Element, name: &str, value: Option<&str>) {
    match value {
        Some(value) => {
            if let Some(slot) = element.attrs.iter_mut().find(|(key, _)| key == name) {
                slot.1 = value.to_string();
            } else {
                element.attrs.push((name.to_string(), value.to_string()));
            }
        }
        None => element.attrs.retain(|(key, _)| key != name),
    }
}

fn apply_selected_values(element: &mut Element, wanted: &[String]) {
    let mut matched = false;
    let single = wanted.len() <= 1;
    apply_selected_children(&mut element.children, wanted, &mut matched, single);
}

fn apply_selected_children(
    nodes: &mut [HtmlNode],
    wanted: &[String],
    matched: &mut bool,
    single: bool,
) {
    for node in nodes {
        if let HtmlNode::Element(child) = node {
            if child.tag == "option" {
                let value = child
                    .attr("value")
                    .map(|value| value.to_string())
                    .unwrap_or_else(|| child.text_content());
                let is_wanted =
                    wanted.iter().any(|want| want == &value) && (!single || !*matched);
                if is_wanted {
                    set_snapshot_attr(child, "selected", Some(""));
                    if single {
                        *matched = true;
                    }
                } else {
                    set_snapshot_attr(child, "selected", None);
                }
            } else {
                apply_selected_children(&mut child.children, wanted, matched, single);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use super::*;

    #[test]
    fn parses_queries_by_id_tag_and_selector() {
        let dom = Dom::parse(
            "<body><div id=\"main\" class=\"box\"><p class=\"lead\">One</p><span>Two</span></div></body>",
        );
        let main = dom.get_element_by_id("main").unwrap();
        assert_eq!(dom.tag(main), Some("div"));
        assert_eq!(dom.query_selector("div.box p.lead"), Some(dom.query_selector_all("p")[0]));
        assert_eq!(dom.elements_by_tag_name("p").len(), 1);
        assert_eq!(dom.elements_by_tag_name("*").len(), 4);
        assert_eq!(dom.text_content(main), "OneTwo");
        assert!(dom.matches(main, "body div.box"));
        assert_eq!(dom.query_selector("article"), None);
    }

    #[test]
    fn mutations_reparent_and_keep_document_order() {
        let mut dom = Dom::parse("<div id=\"a\"><span id=\"s\">S</span></div><div id=\"b\"></div>");
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let s = dom.get_element_by_id("s").unwrap();
        let p = dom.create_element("p");
        dom.set_text_content(p, "Hi").unwrap();
        dom.append_child(b, s).unwrap();
        dom.insert_before(b, p, Some(s)).unwrap();
        assert_eq!(dom.children(a).to_vec(), Vec::<NodeId>::new());
        assert_eq!(dom.children(b).to_vec(), vec![p, s]);
        assert_eq!(dom.text_content(b), "HiS");
        assert_eq!(dom.text_content(DOCUMENT), "HiS");
        assert_eq!(
            dom.remove_child(b, p).unwrap(),
            p
        );
        assert_eq!(dom.children(b).to_vec(), vec![s]);
        assert!(dom.append_child(s, b).is_err(), "a cycle is refused");
        let text = dom.create_text("x");
        assert!(dom.append_child(text, b).is_err(), "a text node cannot be a parent");
    }

    #[test]
    fn attributes_and_text_mark_style_and_layout_invalid() {
        let mut dom = Dom::parse("<div id=\"x\">one</div>");
        assert!(!dom.is_dirty());
        assert_eq!(dom.take_invalidation(), Invalidation::NONE);
        let x = dom.get_element_by_id("x").unwrap();
        dom.set_attribute(x, "class", "box").unwrap();
        assert_eq!(
            dom.take_invalidation(),
            Invalidation {
                style: true,
                layout: true
            }
        );
        assert!(!dom.is_dirty(), "flags were consumed");
        let style_rev = dom.style_revision();
        dom.set_text_content(x, "two").unwrap();
        let flags = dom.take_invalidation();
        assert!(flags.layout);
        assert!(
            !flags.style,
            "a non-empty text update does not change selector styles"
        );
        assert_eq!(dom.style_revision(), style_rev);
        assert_eq!(dom.text_content(x), "two");
        assert_eq!(dom.revision(), 2);
        dom.set_text_content(x, "").unwrap();
        assert!(dom.take_invalidation().style, ":empty can change");
        assert!(dom.style_revision() > style_rev);
        dom.remove_attribute(x, "class").unwrap();
        assert_eq!(dom.attr(x, "class"), None);
    }

    #[test]
    fn style_and_textarea_text_and_form_state_bump_style_revision() {
        // `<style>` text is the stylesheet and `<textarea>` text is its
        // baked value: non-empty to non-empty rewrites still change
        // selector results, so they must not take the text-only fast path.
        // Form state (value/checked) is likewise baked into the snapshot
        // selectors match on (`:valid`, `:checked`, `[value=...]`).
        let mut dom = Dom::parse(
            "<style>p { color: red }</style><textarea id=\"t\">abc</textarea>\
             <input id=\"i\" required value=\"ok\"><input id=\"c\" type=\"checkbox\" checked>",
        );
        let style_el = dom.elements_by_tag_name("style")[0];
        let rev = dom.style_revision();
        dom.set_text_content(style_el, "p { color: blue }").unwrap();
        assert!(dom.style_revision() > rev, "style text rewrite");
        assert!(dom.take_invalidation().style);
        let textarea = dom.get_element_by_id("t").unwrap();
        let rev = dom.style_revision();
        dom.set_text_content(textarea, "a").unwrap();
        assert!(dom.style_revision() > rev, "textarea text rewrite");
        let input = dom.get_element_by_id("i").unwrap();
        let rev = dom.style_revision();
        assert!(dom.set_value(input, ""));
        assert!(dom.style_revision() > rev, "value change");
        let checkbox = dom.get_element_by_id("c").unwrap();
        let rev = dom.style_revision();
        assert!(dom.set_checked(checkbox, false));
        assert!(dom.style_revision() > rev, "checked change");
    }

    #[test]
    fn snapshot_renders_mutations_and_collects_style_text() {
        let mut dom = Dom::parse("<style>p { color: red }</style><div id=\"x\"></div>");
        assert_eq!(dom.style_text(), "p { color: red }\n");
        let x = dom.get_element_by_id("x").unwrap();
        let child = dom.create_element("p");
        dom.set_text_content(child, "Added").unwrap();
        dom.append_child(x, child).unwrap();
        let document = dom.to_document();
        assert_eq!(document.children.len(), 2);
        let HtmlNode::Element(div) = &document.children[1] else {
            panic!("expected element");
        };
        assert_eq!(div.children.len(), 1);
        assert_eq!(div.text_content(), "Added");
    }

    #[test]
    fn replace_child_swaps_in_place() {
        let mut dom = Dom::parse("<div id=\"x\"><span>a</span><span>b</span></div>");
        let x = dom.get_element_by_id("x").unwrap();
        let children = dom.children(x).to_vec();
        let replacement = dom.create_element("b");
        dom.set_text_content(replacement, "B").unwrap();
        dom.replace_child(x, replacement, children[0]).unwrap();
        assert_eq!(dom.children(x).to_vec(), vec![replacement, children[1]]);
        assert_eq!(dom.parent(children[0]), None);
        assert_eq!(dom.text_content(x), "Bb");
    }

    #[test]
    fn mutation_records_cover_child_attributes_and_character_data() {
        let mut dom = Dom::parse("<div id=\"x\" class=\"a\">one</div>");
        let x = dom.get_element_by_id("x").unwrap();
        let child = dom.create_element("span");
        dom.append_child(x, child).unwrap();
        dom.set_attribute(child, "title", "t").unwrap();
        dom.set_attribute(child, "title", "u").unwrap();
        dom.remove_attribute(child, "title").unwrap();
        dom.set_text_content(x, "two").unwrap();
        let text_node = dom.create_text("a");
        dom.set_text_content(text_node, "b").unwrap();

        let records = dom.take_mutations();
        assert_eq!(records.len(), 6);
        assert_eq!(records[0].kind, MutationKind::ChildList);
        assert_eq!(records[0].target, x);
        assert_eq!(records[0].added, vec![child]);
        assert_eq!(records[1].kind, MutationKind::Attributes);
        assert_eq!(records[1].attribute_name.as_deref(), Some("title"));
        assert_eq!(records[1].old_value, None);
        assert_eq!(records[2].old_value.as_deref(), Some("t"));
        assert_eq!(records[3].kind, MutationKind::Attributes);
        assert_eq!(records[3].old_value.as_deref(), Some("u"));
        assert_eq!(records[4].kind, MutationKind::ChildList);
        assert_eq!(records[4].target, x);
        assert!(records[4].removed.contains(&child));
        assert_eq!(records[5].kind, MutationKind::CharacterData);
        assert_eq!(records[5].target, text_node);
        assert_eq!(records[5].old_value.as_deref(), Some("a"));
        assert!(dom.take_mutations().is_empty(), "records drain on take");
    }

    #[test]
    fn serialization_and_fragment_insertion_round_trip() {
        let mut dom = Dom::parse(
            "<div id=\"x\" class=\"a b\"><img src=\"a&amp;b\"><p>Hi <b>there</b></p></div>",
        );
        let x = dom.get_element_by_id("x").unwrap();
        assert_eq!(
            dom.outer_html(x),
            "<div id=\"x\" class=\"a b\"><img src=\"a&amp;b\"><p>Hi <b>there</b></p></div>"
        );
        dom.set_inner_html(x, "<span>New</span><br>").unwrap();
        assert_eq!(dom.inner_html(x), "<span>New</span><br>");
        assert_eq!(
            dom.outer_html(x),
            "<div id=\"x\" class=\"a b\"><span>New</span><br></div>"
        );
        let records = dom.take_mutations();
        assert_eq!(records.len(), 1);
        assert_eq!(records[0].kind, MutationKind::ChildList);
        assert_eq!(records[0].added.len(), 2);
        assert_eq!(records[0].removed.len(), 2);
    }

    #[test]
    fn clone_node_and_query_helpers() {
        let mut dom = Dom::parse(
            "<html><head><title>T</title></head><body><div id=\"x\" class=\"a b\"><p class=\"a\">P</p><span name=\"n\">S</span></div></body></html>",
        );
        assert_eq!(dom.document_element().map(|id| dom.tag(id)), Some(Some("html")));
        assert!(dom.head().is_some() && dom.body().is_some());
        let x = dom.get_element_by_id("x").unwrap();
        let p = dom.query_selector("p").unwrap();
        let span = dom.query_selector("span").unwrap();
        assert_eq!(dom.get_elements_by_class_name("a").len(), 2);
        assert_eq!(dom.get_elements_by_class_name("a b"), vec![x]);
        assert_eq!(dom.get_elements_by_name("n"), vec![span]);
        assert_eq!(dom.first_child(x), Some(p));
        assert_eq!(dom.last_child(x), Some(span));
        assert_eq!(dom.next_sibling(p), Some(span));
        assert_eq!(dom.previous_sibling(span), Some(p));
        assert!(dom.contains(x, p) && dom.contains(DOCUMENT, span));
        assert!(!dom.contains(p, x));
        let clone = dom.clone_node(x, true).unwrap();
        assert_ne!(clone, x);
        assert_eq!(dom.parent(clone), None);
        assert_eq!(dom.text_content(clone), "PS");
        assert_eq!(dom.inner_html(clone), dom.inner_html(x));
        let shallow = dom.clone_node(x, false).unwrap();
        assert_eq!(dom.children(shallow).to_vec(), Vec::<NodeId>::new());
    }

    #[test]
    fn selector_combinators_and_attributes_match_the_dom() {
        let dom = Dom::parse(
            "<div id=\"outer\" class=\"wrap\"><p id=\"one\">A</p><p id=\"two\">B</p><span id=\"mid\"></span><em id=\"end\"></em><input id=\"box\" type=\"checkbox\" disabled><input id=\"user\" name=\"username\"></div>",
        );
        let outer = dom.get_element_by_id("outer").unwrap();
        let one = dom.get_element_by_id("one").unwrap();
        let two = dom.get_element_by_id("two").unwrap();
        let mid = dom.get_element_by_id("mid").unwrap();
        let end = dom.get_element_by_id("end").unwrap();
        let boxed = dom.get_element_by_id("box").unwrap();
        let user = dom.get_element_by_id("user").unwrap();
        assert_eq!(dom.query_selector("div.wrap > p"), Some(one));
        assert_eq!(dom.query_selector("div.wrap>p"), Some(one));
        assert_eq!(dom.query_selector("p + p"), Some(two));
        assert_eq!(dom.query_selector("p+p"), Some(two));
        assert_eq!(dom.query_selector("p + span"), Some(mid));
        assert_eq!(dom.query_selector("p ~ em"), Some(end));
        assert_eq!(dom.query_selector("#outer > p + p"), Some(two));
        assert_eq!(dom.query_selector("input[type=\"checkbox\"]"), Some(boxed));
        assert_eq!(dom.query_selector("input[disabled]"), Some(boxed));
        assert_eq!(dom.query_selector("input[name^=\"user\"]"), Some(user));
        assert_eq!(dom.query_selector("[class~=wrap]"), Some(outer));
        assert_eq!(dom.query_selector("div > input:not([type])"), Some(user));
        assert_eq!(dom.query_selector("div > input:bogus"), None);
        assert!(dom.matches(one, "div.wrap > p"));
        assert!(dom.matches(two, "p + p"));
        assert!(!dom.matches(one, "p + p"));
    }

    #[test]
    fn mutation_observers_filter_batch_and_flush_records() {
        let mut dom = Dom::parse("<div id=\"box\" class=\"a\">one</div><div id=\"other\"></div>");
        let box_id = dom.get_element_by_id("box").unwrap();
        let other = dom.get_element_by_id("other").unwrap();
        let seen1 = Rc::new(RefCell::new(Vec::<Vec<MutationRecord>>::new()));
        let sink1 = seen1.clone();
        let observer1 = dom.add_mutation_observer(
            box_id,
            MutationObserverInit::new()
                .child_list()
                .attributes()
                .attribute_filter(&["class"]),
            move |records, _| sink1.borrow_mut().push(records.to_vec()),
        );
        assert_eq!(dom.observer_count(), 1);

        dom.set_attribute(box_id, "title", "x").unwrap();
        dom.set_attribute(other, "class", "b").unwrap();
        assert_eq!(dom.flush_mutation_observers(), 0, "filtered and out of scope");

        let child = dom.create_element("span");
        dom.append_child(box_id, child).unwrap();
        dom.set_attribute(box_id, "class", "c").unwrap();
        dom.set_text_content(box_id, "two").unwrap();
        assert_eq!(dom.flush_mutation_observers(), 1);
        let batches = seen1.borrow().clone();
        assert_eq!(batches.len(), 1);
        assert_eq!(batches[0].len(), 3);
        assert_eq!(batches[0][0].kind, MutationKind::ChildList);
        assert_eq!(batches[0][1].kind, MutationKind::Attributes);
        assert_eq!(batches[0][1].attribute_name.as_deref(), Some("class"));
        assert_eq!(batches[0][1].old_value, None, "old_value was not requested");
        assert_eq!(batches[0][2].kind, MutationKind::ChildList);
        assert_eq!(dom.flush_mutation_observers(), 0, "the batch drained");

        let seen2 = Rc::new(RefCell::new(Vec::<Vec<MutationRecord>>::new()));
        let sink2 = seen2.clone();
        let observer2 = dom.add_mutation_observer(
            box_id,
            MutationObserverInit::new()
                .subtree()
                .character_data()
                .character_data_old_value(),
            move |records, _| sink2.borrow_mut().push(records.to_vec()),
        );
        let text_node = dom.create_text("t");
        dom.append_child(box_id, text_node).unwrap();
        dom.set_text_content(text_node, "u").unwrap();
        assert_eq!(dom.flush_mutation_observers(), 2);
        let second = seen2.borrow().clone();
        assert_eq!(second.len(), 1);
        assert_eq!(second[0].len(), 1);
        assert_eq!(second[0][0].kind, MutationKind::CharacterData);
        assert_eq!(second[0][0].target, text_node);
        assert_eq!(second[0][0].old_value.as_deref(), Some("t"));
        assert_eq!(seen1.borrow().len(), 2, "the first observer saw the new child");

        dom.remove_mutation_observer(observer1);
        dom.remove_mutation_observer(observer2);
        assert_eq!(dom.observer_count(), 0);
        dom.set_attribute(box_id, "class", "d").unwrap();
        assert_eq!(dom.flush_mutation_observers(), 0);
    }

    #[test]
    fn mutation_observer_callback_mutations_queue_for_next_flush() {
        let mut dom = Dom::parse("<div id=\"box\"></div>");
        let box_id = dom.get_element_by_id("box").unwrap();
        let calls = Rc::new(RefCell::new(Vec::<usize>::new()));
        let sink = calls.clone();
        dom.add_mutation_observer(
            box_id,
            MutationObserverInit::new()
                .attributes()
                .attribute_filter(&["data-tick"]),
            move |records, dom| {
                let first = {
                    let mut seen = sink.borrow_mut();
                    seen.push(records.len());
                    seen.len() == 1
                };
                if first {
                    dom.set_attribute(box_id, "data-tick", "2").unwrap();
                }
            },
        );
        dom.set_attribute(box_id, "data-tick", "1").unwrap();
        assert_eq!(dom.flush_mutation_observers(), 1);
        assert_eq!(*calls.borrow(), vec![1]);
        assert_eq!(dom.flush_mutation_observers(), 1);
        assert_eq!(*calls.borrow(), vec![1, 1]);
        assert_eq!(dom.flush_mutation_observers(), 0);
    }

    #[test]
    fn selector_pseudo_classes_follow_live_dom_state() {
        let mut dom = Dom::parse(
            "<form><input id=\"c\" type=\"checkbox\"><input id=\"t\" type=\"text\">\
             <fieldset disabled><input id=\"d\"></fieldset>\
             <ul><li id=\"a\"></li><li id=\"b\"></li></ul>\
             <div id=\"empty\"></div><div id=\"full\">x</div></form>",
        );
        let checkbox = dom.get_element_by_id("c").unwrap();
        let text = dom.get_element_by_id("t").unwrap();
        let disabled = dom.get_element_by_id("d").unwrap();
        let first = dom.get_element_by_id("a").unwrap();
        let second = dom.get_element_by_id("b").unwrap();
        let empty = dom.get_element_by_id("empty").unwrap();
        let full = dom.get_element_by_id("full").unwrap();

        assert!(!dom.matches(checkbox, "input:checked"));
        dom.click(checkbox);
        assert!(dom.matches(checkbox, "input:checked"));
        assert_eq!(dom.query_selector("input:checked"), Some(checkbox));
        assert_eq!(dom.query_selector("input:not(:checked)"), Some(text));
        assert!(dom.matches(disabled, "input:disabled"));
        assert_eq!(dom.query_selector("input:disabled"), Some(disabled));
        assert!(dom.matches(text, "input:not(:disabled)"));
        assert_eq!(dom.query_selector("li:first-child"), Some(first));
        assert_eq!(dom.query_selector("li:last-child"), Some(second));
        assert_eq!(dom.query_selector("li:not(:first-child)"), Some(second));
        assert!(dom.matches(empty, "div:empty"));
        assert!(!dom.matches(full, "div:empty"));
        assert!(!dom.matches(text, "input:focus"));
        assert!(dom.focus(text));
        assert!(dom.matches(text, "input:focus"));
        assert_eq!(dom.query_selector("input:focus"), Some(text));
    }

    #[test]
    fn selector_validity_pseudo_classes_follow_constraints() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"a\" required><input id=\"b\" readonly required><input id=\"c\" required></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let a = dom.get_element_by_id("a").unwrap();
        let readonly = dom.get_element_by_id("b").unwrap();
        let c = dom.get_element_by_id("c").unwrap();
        assert_eq!(dom.query_selector("input:invalid"), Some(a));
        assert_eq!(dom.query_selector("form:invalid"), Some(form));
        assert_eq!(dom.query_selector("input:valid"), None);
        assert!(!dom.matches(readonly, "input:valid"));
        assert!(!dom.matches(readonly, "input:invalid"));
        dom.set_value(a, "x");
        assert!(dom.matches(a, "input:valid"));
        dom.set_value(c, "y");
        assert!(dom.matches(form, "form:valid"));
        assert_eq!(dom.query_selector("input:valid"), Some(a));
    }

    #[test]
    fn selector_nth_and_type_pseudo_classes_follow_live_dom() {
        let dom = Dom::parse(
            "<div id=\"wrap\"><ul><li>one</li><li class=\"mid\">two</li><li>three</li></ul><p>a</p><p>b</p></div>",
        );
        let first = dom.query_selector("li:nth-child(1)").unwrap();
        let second = dom.query_selector("li:nth-child(2)").unwrap();
        let third = dom.query_selector("li:nth-child(3)").unwrap();
        assert_eq!(dom.query_selector("li:nth-child(even)"), Some(second));
        assert_eq!(dom.query_selector("li:nth-child(odd)"), Some(first));
        assert_eq!(dom.query_selector("li:nth-last-child(1)"), Some(third));
        assert_eq!(dom.query_selector("li:nth-last-child(2)"), Some(second));
        assert_eq!(dom.query_selector("li:nth-child(2n+1)"), Some(first));
        assert_eq!(dom.query_selector("li:first-of-type"), Some(first));
        assert_eq!(dom.query_selector("li:last-of-type"), Some(third));
        assert_eq!(dom.query_selector("li:only-of-type"), None);
        assert_eq!(dom.query_selector("li:only-child"), None);
        assert_eq!(
            dom.query_selector("p:nth-of-type(2)"),
            dom.query_selector("p + p")
        );
        assert_eq!(
            dom.query_selector("p:nth-last-of-type(1)"),
            dom.query_selector("p + p")
        );
        // :root is the document element, not any top-level fragment node.
        assert_eq!(dom.query_selector(":root"), dom.query_selector("div"));
        assert_eq!(dom.query_selector("li:is(.mid)"), Some(second));
        assert_eq!(dom.query_selector("li:where(.mid, .none)"), Some(second));
        assert_eq!(dom.query_selector("li:is(.none, .mid)"), Some(second));
        assert_eq!(dom.query_selector("li:is(.none)"), None);
    }

    #[test]
    fn insert_adjacent_html_places_fragments() {
        let mut dom = Dom::parse(
            "<div id=\"p\"><span id=\"a\">x</span><span id=\"b\">y</span></div>",
        );
        let p = dom.get_element_by_id("p").unwrap();
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        dom.insert_adjacent_html(p, "afterbegin", "<em id=\"first\">f</em>")
            .unwrap();
        dom.insert_adjacent_html(p, "beforeend", "<u id=\"last\">l</u>")
            .unwrap();
        dom.insert_adjacent_html(
            a,
            "beforebegin",
            "<b id=\"before\">1</b><b id=\"before2\">2</b>",
        )
        .unwrap();
        dom.insert_adjacent_html(b, "afterend", "tail").unwrap();
        assert_eq!(
            dom.inner_html(p),
            "<em id=\"first\">f</em><b id=\"before\">1</b><b id=\"before2\">2</b><span id=\"a\">x</span><span id=\"b\">y</span>tail<u id=\"last\">l</u>"
        );
        assert_eq!(dom.text_content(p), "f12xytaill");
        assert!(dom.insert_adjacent_html(p, "sideways", "<i></i>").is_err());
        assert!(dom.insert_adjacent_html(0, "beforebegin", "<i></i>").is_err());
        let before = dom.get_element_by_id("before").unwrap();
        let before2 = dom.get_element_by_id("before2").unwrap();
        assert_eq!(dom.next_sibling(before), Some(before2));
        assert_eq!(dom.next_sibling(before2), Some(a));
        assert_eq!(dom.previous_sibling(a), Some(before2));
    }

    #[test]
    fn selector_lang_and_attribute_flags_follow_the_live_dom() {
        let dom = Dom::parse(
            "<html lang=\"en-GB\"><body>\
             <p id=\"a\" lang=\"fr\">x</p><p id=\"b\">y</p>\
             <input id=\"c\" type=\"TEXT\"></body></html>",
        );
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let c = dom.get_element_by_id("c").unwrap();
        assert!(dom.matches(a, "p:lang(fr)"));
        assert!(!dom.matches(a, "p:lang(en)"));
        assert!(!dom.matches(b, "p:lang(fr)"));
        assert!(dom.matches(b, "p:lang(en)"));
        assert_eq!(dom.query_selector("input[type=\"text\" i]"), Some(c));
        assert!(!dom.matches(c, "input[type=\"text\"]"));
        assert!(dom.matches(c, "input[type=\"text\" i]"));
        assert_eq!(dom.query_selector("p:lang(fr)"), Some(a));
    }

    #[test]
    fn node_cap_limits_parse_creation_html_insertion_and_cloning() {
        let spans: String = (0..20).map(|_| "<span>x</span>").collect();
        let mut dom = Dom::parse_with_limit(&spans, 5);
        assert_eq!(dom.max_nodes(), 5);
        assert!(dom.node_count() <= 5, "count {}", dom.node_count());
        assert!(dom.at_node_limit());
        assert!(dom.try_create_element("div").is_err());

        let mut dom = Dom::parse_with_limit("<div id=\"d\"></div>", 10);
        let d = dom.get_element_by_id("d").unwrap();
        assert!(dom.set_inner_html(d, "<span>a</span>").is_ok());
        let mut tight = Dom::parse_with_limit("<div id=\"d\"></div>", 5);
        let d = tight.get_element_by_id("d").unwrap();
        let refused = tight.set_inner_html(d, "<span>a</span><span>b</span>");
        assert!(refused.is_err(), "{refused:?}");
        assert!(refused.unwrap_err().message.contains("DOM node limit"));
        assert!(tight
            .insert_adjacent_html(d, "beforeend", "<i>a</i><i>b</i>")
            .is_err());

        let mut dom = Dom::parse_with_limit("<div id=\"d\"><span>a</span></div>", 10);
        let d = dom.get_element_by_id("d").unwrap();
        dom.set_max_nodes(dom.node_count());
        assert!(dom.clone_node(d, true).is_err());

        let mut dom = Dom::parse(&spans);
        let before = dom.node_count();
        dom.set_max_nodes(5);
        assert!(before > 5);
        assert!(dom.node_count() <= 5, "trimmed count {}", dom.node_count());
        assert!(dom.get_element_by_id("d").is_none());
    }

    #[test]
    fn scroll_offset_is_stored_and_baked_into_layout_snapshots() {
        let mut dom = Dom::parse("<div id=\"sc\"></div>");
        let sc = dom.get_element_by_id("sc").unwrap();
        assert_eq!(dom.scroll_offset(sc), (0, 0));
        let revision = dom.revision();
        assert_eq!(dom.set_scroll_offset(sc, 12, 7), (12, 7));
        assert_eq!(dom.scroll_offset(sc), (12, 7));
        assert!(dom.revision() > revision, "scroll change invalidates");
        assert!(dom.invalidation().layout);
        assert_eq!(dom.set_scroll_offset(sc, -4, -1), (0, 0));
        assert_eq!(dom.scroll_offset(sc), (0, 0));
        dom.set_scroll_offset(sc, 3, 4);
        let document = dom.to_document();
        let element = match &document.children[0] {
            HtmlNode::Element(element) => element,
            _ => panic!("expected an element snapshot"),
        };
        assert_eq!(element.scroll_left, 3);
        assert_eq!(element.scroll_top, 4);
        assert_eq!(
            dom.set_scroll_offset(DOCUMENT, 5, 5),
            (0, 0),
            "the document node is not an element"
        );
    }

    #[test]
    fn node_identity_comparison_and_normalize_follow_dom_semantics() {
        let mut dom = Dom::parse(
            "<div id=\"a\">hi <b>x</b></div><p id=\"p\">tail</p>",
        );
        let a = dom.get_element_by_id("a").unwrap();
        let p = dom.get_element_by_id("p").unwrap();
        let text = dom.children(a)[0];
        let bold = dom.query_selector("b").unwrap();
        assert_eq!(dom.node_value(text).as_deref(), Some("hi "));
        assert_eq!(dom.node_value(a), None);
        dom.set_node_value(text, "hello ").unwrap();
        assert_eq!(dom.text_content(text), "hello ");

        let clone = dom.clone_node(bold, true).unwrap();
        assert!(dom.is_equal_node(bold, clone), "structurally equal trees");
        dom.set_attribute(bold, "class", "hot").unwrap();
        assert!(!dom.is_equal_node(bold, clone), "attributes participate");
        dom.remove_attribute(bold, "class").unwrap();
        assert!(dom.is_equal_node(bold, clone));

        assert_eq!(dom.compare_document_position(a, a), 0);
        assert_eq!(dom.compare_document_position(a, bold), 16 | 4);
        assert_eq!(dom.compare_document_position(bold, a), 8 | 2);
        assert_eq!(dom.compare_document_position(a, p), 4);
        assert_eq!(dom.compare_document_position(p, a), 2);
        let detached = dom.create_element("span");
        assert_eq!(dom.compare_document_position(a, detached), 1);

        dom.set_design_mode(true);
        assert!(dom.design_mode());
        assert!(dom.has_focus());
        dom.set_focus(false);
        assert!(!dom.has_focus());

        let mut merged = Dom::parse("<div id=\"m\"></div>");
        let m = merged.get_element_by_id("m").unwrap();
        let one = merged.create_text("one ");
        let two = merged.create_text("two");
        let empty = merged.create_text("");
        merged.append_child(m, one).unwrap();
        merged.append_child(m, two).unwrap();
        merged.append_child(m, empty).unwrap();
        assert_eq!(merged.normalize(m), 2, "one merge and one empty removal");
        assert_eq!(merged.children(m).len(), 1);
        assert_eq!(merged.text_content(m), "one two");
    }

    #[test]
    fn compiled_selectors_are_cached_and_closest_matches_ancestors() {
        let dom = Dom::parse(
            "<div id=\"outer\" class=\"wrap\"><section class=\"panel\"><button id=\"btn\" class=\"btn\">go</button></section></div>",
        );
        // The per-thread cache hands back the same compiled matcher for a
        // repeated selector (job 00001138: closest re-parsed per ancestor).
        let first = compile_selector("div.wrap .btn").expect("valid selector");
        let second = compile_selector("div.wrap .btn").expect("cached selector");
        assert!(Rc::ptr_eq(&first, &second), "compiled selector is cached");
        assert!(compile_selector("div >").is_none());

        let btn = dom.get_element_by_id("btn").unwrap();
        let outer = dom.get_element_by_id("outer").unwrap();
        assert!(dom.matches(btn, "div.wrap .btn"));
        assert!(dom.matches_compiled(btn, &first));
        assert_eq!(dom.closest_matching(btn, ".wrap"), Some(outer));
        assert_eq!(dom.closest_matching(btn, ".missing"), None);
        assert_eq!(dom.closest_matching(btn, "button"), Some(btn));
    }
}
