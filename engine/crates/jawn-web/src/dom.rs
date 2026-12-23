//! The live DOM for `jawn-web` (A2).
//!
//! The HTML parser produces an immutable tree; this module turns it into an
//! arena of mutable nodes with stable [`NodeId`] handles, parent/child links,
//! attribute and text mutation, id/tag/selector queries, and style/layout
//! invalidation flags a renderer can consume. Event listeners live in
//! `events.rs` and form state in `forms.rs`; both are fields on [`Dom`].

use std::collections::HashMap;
use std::fmt;

use crate::css::{Selector, SelectorTarget};
use crate::events::{Listener, ListenerId};
use crate::forms::ElementState;
use crate::html::{self, Document, Element, Node as HtmlNode};

/// A stable handle to a DOM node (its index in the arena).
pub type NodeId = usize;

/// The document root handle.
pub const DOCUMENT: NodeId = 0;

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

/// The live document tree plus listeners, form state and dirty flags.
pub struct Dom {
    pub(crate) nodes: Vec<DomNode>,
    pub(crate) listeners: HashMap<ListenerId, Listener>,
    pub(crate) next_listener_id: u64,
    pub(crate) form_state: HashMap<NodeId, ElementState>,
    pub(crate) active_element: Option<NodeId>,
    pub(crate) mutations: Vec<MutationRecord>,
    pub(crate) revision: u64,
    pub(crate) invalidation: Invalidation,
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
            form_state: HashMap::new(),
            active_element: None,
            mutations: Vec::new(),
            revision: 0,
            invalidation: Invalidation::NONE,
        }
    }

    /// Parse an HTML document into a live DOM.
    pub fn parse(html_text: &str) -> Dom {
        let document = html::parse(html_text);
        let mut dom = Dom::new();
        dom.add_html_children(DOCUMENT, &document.children);
        dom
    }

    fn add_html_children(&mut self, parent: NodeId, nodes: &[HtmlNode]) {
        for node in nodes {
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
    pub fn invalidation(&self) -> Invalidation {
        self.invalidation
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

    /// Take the mutation records queued since the last call.
    pub fn take_mutations(&mut self) -> Vec<MutationRecord> {
        std::mem::take(&mut self.mutations)
    }

    /// The mutation records queued so far, without draining them.
    pub fn pending_mutations(&self) -> &[MutationRecord] {
        &self.mutations
    }

    pub(crate) fn record(&mut self, record: MutationRecord) {
        self.mutations.push(record);
    }

    pub(crate) fn invalidate(&mut self, invalidation: Invalidation) {
        self.invalidation.merge(invalidation);
        self.revision += 1;
    }

    pub(crate) fn invalidate_all(&mut self) {
        self.invalidate(Invalidation {
            style: true,
            layout: true,
        });
    }

    pub(crate) fn invalidate_layout(&mut self) {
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
        let Some(parsed) = Selector::parse(selector) else {
            return false;
        };
        self.matches_selector(id, &parsed)
    }

    fn matches_selector(&self, id: NodeId, selector: &Selector) -> bool {
        let Some(element) = self.nodes.get(id).and_then(|node| node.element()) else {
            return false;
        };
        let ancestor_ids: Vec<NodeId> = self.ancestors(id).into_iter().rev().collect();
        let ancestors: Vec<&DomElement> = ancestor_ids
            .iter()
            .filter_map(|&ancestor| self.nodes[ancestor].element())
            .collect();
        selector.matches(element, &ancestors)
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
        let document = html::parse(html_text);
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

    /// Copy a node (deep when `deep` is true) as a detached node.
    pub fn clone_node(&mut self, node: NodeId, deep: bool) -> Result<NodeId, DomError> {
        let Some(dom_node) = self.nodes.get(node) else {
            return Err(DomError::new("unknown node"));
        };
        let kind = dom_node.kind.clone();
        let children = if deep { dom_node.children.clone() } else { Vec::new() };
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

    pub fn create_element(&mut self, tag: &str) -> NodeId {
        let id = self.nodes.len();
        self.nodes.push(DomNode {
            parent: None,
            children: Vec::new(),
            kind: NodeKind::Element(DomElement::new(tag)),
        });
        id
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

    pub fn create_comment(&mut self, text: &str) -> NodeId {
        let id = self.nodes.len();
        self.nodes.push(DomNode {
            parent: None,
            children: Vec::new(),
            kind: NodeKind::Comment(text.to_string()),
        });
        id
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
        let old_text = match &mut self.nodes[node].kind {
            NodeKind::Text(existing) => {
                let old = existing.clone();
                *existing = text.to_string();
                Some(old)
            }
            _ => None,
        };
        if let Some(old_value) = old_text {
            self.record(MutationRecord {
                kind: MutationKind::CharacterData,
                target: node,
                added: Vec::new(),
                removed: Vec::new(),
                attribute_name: None,
                old_value: Some(old_value),
            });
            self.invalidate_all();
            return Ok(());
        }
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
        self.invalidate_all();
        Ok(())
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
                    out.push(HtmlNode::Element(element));
                }
                NodeKind::Text(text) => out.push(HtmlNode::Text(text.clone())),
                NodeKind::Comment(_) | NodeKind::Document => {}
            }
        }
        out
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

#[cfg(test)]
mod tests {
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
        dom.set_text_content(x, "two").unwrap();
        let flags = dom.take_invalidation();
        assert!(flags.layout);
        assert_eq!(dom.text_content(x), "two");
        assert_eq!(dom.revision(), 2);
        dom.remove_attribute(x, "class").unwrap();
        assert_eq!(dom.attr(x, "class"), None);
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
}
