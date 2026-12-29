//! Document selection and range points for `jawn-web` (A2).
//!
//! A [`DocumentSelection`] pairs an anchor and focus [`SelectionPoint`] (a DOM
//! node plus a child or character offset), like the browser `Selection` model
//! behind `window.getSelection()`. Text controls keep their own per-control
//! caret in `forms.rs`; this is the document-level selection with text
//! extraction, validation and `selectionchange` dispatch.

use crate::dom::{Dom, NodeId, NodeKind, DOCUMENT};
use crate::events::Event;

/// One end of a document selection: a node and an offset (a child index for
/// elements/document, a character index for text nodes).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct SelectionPoint {
    pub node: NodeId,
    pub offset: usize,
}

impl SelectionPoint {
    pub fn new(node: NodeId, offset: usize) -> SelectionPoint {
        SelectionPoint { node, offset }
    }
}

/// The document-level selection: `anchor` stays put while `focus` moves.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct DocumentSelection {
    pub anchor: SelectionPoint,
    pub focus: SelectionPoint,
}

impl DocumentSelection {
    pub fn new(anchor: SelectionPoint, focus: SelectionPoint) -> DocumentSelection {
        DocumentSelection { anchor, focus }
    }

    /// True when the selection has no extent.
    pub fn is_collapsed(&self) -> bool {
        self.anchor == self.focus
    }
}

impl Dom {
    /// The current document-level selection.
    pub fn document_selection(&self) -> DocumentSelection {
        self.document_selection
    }

    /// Whether a point addresses an existing node and an in-range offset.
    pub fn valid_selection_point(&self, point: SelectionPoint) -> bool {
        match self.kind(point.node) {
            Some(NodeKind::Text(text)) => point.offset <= text.chars().count(),
            Some(NodeKind::Comment(text)) => point.offset <= text.chars().count(),
            Some(NodeKind::Element(_)) | Some(NodeKind::Document) => {
                point.offset <= self.children(point.node).len()
            }
            None => false,
        }
    }

    fn child_text_len(&self, node: NodeId) -> usize {
        match self.kind(node) {
            Some(NodeKind::Text(text)) => text.chars().count(),
            Some(NodeKind::Element(_)) | Some(NodeKind::Document) => self
                .children(node)
                .iter()
                .map(|&child| self.child_text_len(child))
                .sum(),
            _ => 0,
        }
    }

    /// The character offset of `point` in the document's text stream.
    pub fn selection_point_offset(&self, point: SelectionPoint) -> Option<usize> {
        if !self.valid_selection_point(point) {
            return None;
        }
        let mut before = 0usize;
        if self.locate_point(DOCUMENT, point, &mut before) {
            Some(before)
        } else {
            None
        }
    }

    fn locate_point(&self, node: NodeId, point: SelectionPoint, before: &mut usize) -> bool {
        if node == point.node {
            match self.kind(node) {
                Some(NodeKind::Text(text)) => {
                    *before += point.offset.min(text.chars().count());
                    return true;
                }
                Some(NodeKind::Comment(_)) => return true,
                Some(NodeKind::Element(_)) | Some(NodeKind::Document) => {
                    let children = self.children(node);
                    let upto = point.offset.min(children.len());
                    for &child in &children[..upto] {
                        *before += self.child_text_len(child);
                    }
                    return true;
                }
                None => return false,
            }
        }
        for &child in self.children(node) {
            if self.contains(child, point.node) {
                return self.locate_point(child, point, before);
            }
            *before += self.child_text_len(child);
        }
        false
    }

    /// The ordered start and end points of the document selection.
    pub fn selection_points(&self) -> (SelectionPoint, SelectionPoint) {
        let selection = self.document_selection;
        let anchor = self.selection_point_offset(selection.anchor);
        let focus = self.selection_point_offset(selection.focus);
        match (anchor, focus) {
            (Some(a), Some(f)) if a > f => (selection.focus, selection.anchor),
            _ => (selection.anchor, selection.focus),
        }
    }

    /// The text covered by the document selection.
    pub fn selection_text(&self) -> String {
        let (start_point, end_point) = self.selection_points();
        let (Some(start), Some(end)) = (
            self.selection_point_offset(start_point),
            self.selection_point_offset(end_point),
        ) else {
            return String::new();
        };
        if end <= start {
            return String::new();
        }
        self.text_content(DOCUMENT)
            .chars()
            .skip(start)
            .take(end - start)
            .collect()
    }

    /// The text between two validated points, ordered by document position;
    /// `None` when either point is out of range.
    pub fn range_text(&self, start: SelectionPoint, end: SelectionPoint) -> Option<String> {
        let a = self.selection_point_offset(start)?;
        let b = self.selection_point_offset(end)?;
        let (low, high) = if a <= b { (a, b) } else { (b, a) };
        Some(
            self.text_content(DOCUMENT)
                .chars()
                .skip(low)
                .take(high - low)
                .collect(),
        )
    }

    /// Whether two validated points collapse to an empty range.
    pub fn range_collapsed(&self, start: SelectionPoint, end: SelectionPoint) -> bool {
        match (
            self.selection_point_offset(start),
            self.selection_point_offset(end),
        ) {
            (Some(a), Some(b)) => a == b,
            _ => false,
        }
    }

    fn set_selection_points(
        &mut self,
        anchor: SelectionPoint,
        focus: SelectionPoint,
    ) -> bool {
        if !self.valid_selection_point(anchor) || !self.valid_selection_point(focus) {
            return false;
        }
        let next = DocumentSelection::new(anchor, focus);
        if next == self.document_selection {
            return true;
        }
        self.document_selection = next;
        self.dispatch_event(
            DOCUMENT,
            Event::new("selectionchange")
                .with_bubbles(false)
                .with_cancelable(false),
        );
        true
    }

    /// Set the document selection's anchor and focus (either order).
    pub fn set_document_selection(
        &mut self,
        anchor: SelectionPoint,
        focus: SelectionPoint,
    ) -> bool {
        self.set_selection_points(anchor, focus)
    }

    /// Collapse the document selection to one point.
    pub fn collapse_document_selection(&mut self, node: NodeId, offset: usize) -> bool {
        let point = SelectionPoint::new(node, offset);
        self.set_selection_points(point, point)
    }

    /// Move the focus while keeping the anchor (extend a selection).
    pub fn extend_document_selection(&mut self, node: NodeId, offset: usize) -> bool {
        let focus = SelectionPoint::new(node, offset);
        self.set_selection_points(self.document_selection.anchor, focus)
    }

    /// Select all children/text of `node` (the `Range.selectNodeContents`
    /// shape): `0` to the child count or character length.
    pub fn select_all_children(&mut self, node: NodeId) -> bool {
        let end = match self.kind(node) {
            Some(NodeKind::Text(text)) => text.chars().count(),
            Some(NodeKind::Comment(text)) => text.chars().count(),
            Some(NodeKind::Element(_)) | Some(NodeKind::Document) => {
                self.children(node).len()
            }
            None => return false,
        };
        self.set_selection_points(
            SelectionPoint::new(node, 0),
            SelectionPoint::new(node, end),
        )
    }

    /// Select the whole document.
    pub fn select_all_document(&mut self) -> bool {
        self.select_all_children(DOCUMENT)
    }

    /// Clear the document selection (collapse at the document start).
    pub fn clear_document_selection(&mut self) -> bool {
        self.collapse_document_selection(DOCUMENT, 0)
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use super::*;

    #[test]
    fn document_selection_validates_offsets_and_extracts_text() {
        let mut dom = Dom::parse(
            "<div id=\"a\">Hello <b id=\"b\">big</b> world</div><p id=\"p\">tail</p>",
        );
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let p = dom.get_element_by_id("p").unwrap();
        let text_a = dom.children(a)[0];
        let text_b = dom.children(b)[0];
        let text_p = dom.children(p)[0];

        assert!(dom.valid_selection_point(SelectionPoint::new(text_a, 6)));
        assert!(!dom.valid_selection_point(SelectionPoint::new(text_a, 7)));
        assert!(!dom.valid_selection_point(SelectionPoint::new(9999, 0)));
        assert_eq!(dom.selection_point_offset(SelectionPoint::new(text_b, 0)), Some(6));
        assert_eq!(dom.selection_point_offset(SelectionPoint::new(text_p, 4)), Some(19));

        let events = Rc::new(RefCell::new(Vec::new()));
        let events_in = Rc::clone(&events);
        dom.add_event_listener(DOCUMENT, "selectionchange", false, move |event, _dom| {
            events_in.borrow_mut().push(event.kind.clone());
        });

        assert!(dom.collapse_document_selection(text_a, 2));
        assert!(dom.document_selection().is_collapsed());
        assert_eq!(dom.selection_text(), "");
        assert_eq!(events.borrow().len(), 1);

        // Backwards selection still reads forward.
        assert!(dom.set_document_selection(
            SelectionPoint::new(text_p, 3),
            SelectionPoint::new(text_a, 2),
        ));
        assert_eq!(dom.selection_text(), "llo big worldtai");
        let (start, end) = dom.selection_points();
        assert_eq!(start, SelectionPoint::new(text_a, 2));
        assert_eq!(end, SelectionPoint::new(text_p, 3));

        // Extending moves only the focus; an invalid point is refused.
        assert!(!dom.extend_document_selection(text_p, 99));
        assert!(dom.collapse_document_selection(text_a, 0));
        assert!(dom.extend_document_selection(text_b, 2));
        assert_eq!(dom.selection_text(), "Hello bi");
        assert_eq!(dom.document_selection().anchor, SelectionPoint::new(text_a, 0));

        assert!(dom.select_all_document());
        assert_eq!(dom.selection_text(), "Hello big worldtail");
        assert!(dom.select_all_children(a));
        assert_eq!(dom.selection_text(), "Hello big world");
        assert!(dom.clear_document_selection());
        assert_eq!(dom.document_selection().anchor, SelectionPoint::new(DOCUMENT, 0));
        assert_eq!(events.borrow().len(), 7);

        // An unchanged selection does not dispatch again.
        assert!(dom.clear_document_selection());
        assert_eq!(events.borrow().len(), 7);
    }

    #[test]
    fn range_text_orders_points_and_rejects_bad_offsets() {
        let dom = Dom::parse("<div id=\"a\">Hello <b>big</b> world</div>");
        let a = dom.get_element_by_id("a").unwrap();
        let first = dom.children(a)[0];
        let bold = dom.query_selector("b").unwrap();
        let bold_text = dom.children(bold)[0];
        assert_eq!(
            dom.range_text(
                SelectionPoint::new(first, 2),
                SelectionPoint::new(bold_text, 2)
            ),
            Some("llo bi".to_string())
        );
        assert_eq!(
            dom.range_text(
                SelectionPoint::new(bold_text, 2),
                SelectionPoint::new(first, 2)
            ),
            Some("llo bi".to_string()),
            "a backwards range reads forward"
        );
        assert_eq!(
            dom.range_text(
                SelectionPoint::new(first, 1),
                SelectionPoint::new(first, 1)
            ),
            Some(String::new())
        );
        assert!(dom.range_collapsed(
            SelectionPoint::new(first, 1),
            SelectionPoint::new(first, 1)
        ));
        assert!(!dom.range_collapsed(
            SelectionPoint::new(first, 0),
            SelectionPoint::new(first, 1)
        ));
        assert_eq!(
            dom.range_text(
                SelectionPoint::new(first, 99),
                SelectionPoint::new(bold_text, 0)
            ),
            None
        );
    }
}
