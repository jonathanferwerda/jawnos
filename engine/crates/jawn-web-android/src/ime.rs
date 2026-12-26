//! Android IME and soft-keyboard input for the `jawn-web` host (A8).
//!
//! Android's `InputConnection` calls are mapped to the live DOM's existing
//! editing and composition API: preedit start/update/commit/cancel become
//! `compositionstart`/`compositionupdate`/`compositionend`, committed text and
//! surrounding deletes edit the focused control's value, selection updates set
//! the caret, and hardware keys go through the bubbling `keydown` path. The
//! bridge is pure Rust over `jawn-web`'s public DOM API and is tested on the
//! desktop.

use jawn_web::{Event, JsRuntime, NodeId, Page};


/// One Android `InputConnection` / key event entering the bridge.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AndroidImeEvent {
    BeginComposing,
    UpdateComposing(String),
    Commit(String),
    CancelComposing,
    Delete { before: usize, after: usize },
    SetSelection { start: usize, end: usize },
    Key(String),
}

/// What one IME event did on the focused control.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ImeOutcome {
    /// The active control, when the event had one.
    pub target: Option<NodeId>,
    /// True when that control accepts text (the host should show the IME).
    pub editable: bool,
    /// True while a preedit composition is in flight.
    pub composing: bool,
    /// True when the event dispatched or edited anything.
    pub handled: bool,
    /// True when the control's value/selection changed.
    pub changed: bool,
}

/// Maps Android IME operations onto `jawn-web`'s DOM editing API.
#[derive(Clone, Debug, Default)]
pub struct ImeBridge;

impl ImeBridge {
    pub fn new() -> ImeBridge {
        ImeBridge
    }

    /// Apply one IME event to the focused control of `page`.
    pub fn handle(
        &mut self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        event: AndroidImeEvent,
    ) -> ImeOutcome {
        let Some(node) = page.dom.active_element() else {
            return ImeOutcome::default();
        };
        let editable = page.dom.is_text_editable(node);
        match event {
            AndroidImeEvent::BeginComposing => {
                if !editable {
                    return self.outcome(page, node, editable, false, false);
                }
                let started = page.composition_start_to_js(runtime, node);
                self.outcome(page, node, editable, started, false)
            }
            AndroidImeEvent::UpdateComposing(text) => {
                let updated = page.composition_update_to_js(runtime, node, &text);
                self.outcome(page, node, editable, updated, false)
            }
            AndroidImeEvent::Commit(text) => {
                if !editable {
                    return self.outcome(page, node, editable, false, false);
                }
                let changed = if page.dom.composition_text(node).is_some() {
                    page.composition_commit_to_js(runtime, node, &text)
                } else {
                    page.insert_text_to_js(runtime, node, &text)
                };
                self.outcome(page, node, editable, changed, changed)
            }
            AndroidImeEvent::CancelComposing => {
                let composing = page.dom.composition_text(node).is_some();
                let cancelled = page.composition_cancel_to_js(runtime, node);
                self.outcome(page, node, editable, composing || cancelled, cancelled)
            }
            AndroidImeEvent::Delete { before, after } => {
                if !editable {
                    return self.outcome(page, node, editable, false, false);
                }
                let mut changed = false;
                for _ in 0..before.min(4096) {
                    changed |= page.delete_backward_to_js(runtime, node);
                }
                for _ in 0..after.min(4096) {
                    changed |= page.delete_forward_to_js(runtime, node);
                }
                self.outcome(page, node, editable, changed, changed)
            }
            AndroidImeEvent::SetSelection { start, end } => {
                let changed = page.dom.set_selection(node, start, end);
                self.outcome(page, node, editable, changed, changed)
            }
            AndroidImeEvent::Key(key) => self.handle_key(page, runtime, node, editable, &key),
        }
    }

    fn handle_key(
        &mut self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        editable: bool,
        key: &str,
    ) -> ImeOutcome {
        let event = page.dispatch_event_to_js(
            runtime,
            node,
            Event::new("keydown")
                .with_bubbles(true)
                .with_cancelable(true)
                .with_key(key),
        );
        if event.default_prevented {
            return self.outcome(page, node, editable, true, false);
        }
        let tag = page.dom.tag(node).unwrap_or("").to_string();
        let kind = page.dom.input_type(node);
        let mut changed = false;
        let mut handled = true;
        match key {
            "Backspace" => {
                if editable {
                    changed = page.delete_backward_to_js(runtime, node);
                }
            }
            "Delete" => {
                if editable {
                    changed = page.delete_forward_to_js(runtime, node);
                }
            }
            "Enter" => {
                if tag == "button"
                    || (tag == "input"
                        && matches!(
                            kind.as_str(),
                            "submit" | "reset" | "button" | "image"
                        ))
                {
                    page.click_to_js(runtime, node);
                    changed = true;
                } else if editable {
                    if tag == "textarea" {
                        changed = page.insert_text_to_js(runtime, node, "\n");
                    } else {
                        changed = page.dom.commit_value(node);
                        if changed {
                            self.notify_input(page, runtime, node, "insertText", "");
                        }
                        if tag == "input" {
                            if let Some(form) = page.dom.form_owner(node) {
                                page.dom.submit_form(form);
                                changed = true;
                            }
                        }
                    }
                }
            }
            " " => {
                if tag == "button"
                    || (tag == "input"
                        && matches!(
                            kind.as_str(),
                            "submit" | "reset" | "button" | "checkbox" | "radio"
                        ))
                {
                    page.click_to_js(runtime, node);
                    changed = true;
                } else if editable {
                    changed = page.insert_text_to_js(runtime, node, " ");
                }
            }
            "Tab" => {
                handled = page.dom.focus_next().is_some();
            }
            "ArrowLeft" => {
                if editable {
                    if let Some(selection) = page.dom.selection(node) {
                        let caret = selection.start.saturating_sub(1);
                        changed = page.dom.set_selection(node, caret, caret);
                    }
                }
            }
            "ArrowRight" => {
                if editable {
                    if let Some(selection) = page.dom.selection(node) {
                        let last = page.dom.value(node).unwrap_or_default().chars().count();
                        let caret = if selection.is_caret() {
                            (selection.end + 1).min(last)
                        } else {
                            selection.end
                        };
                        changed = page.dom.set_selection(node, caret, caret);
                    }
                }
            }
            "Home" => {
                if editable {
                    changed = page.dom.set_selection(node, 0, 0);
                }
            }
            "End" => {
                if editable {
                    let end = page.dom.value(node).unwrap_or_default().chars().count();
                    changed = page.dom.set_selection(node, end, end);
                }
            }
            other if other.chars().count() == 1 => {
                let ch = other.chars().next().unwrap_or('\0');
                if editable
                    && !ch.is_control()
                    && page.dom.composition_text(node).is_none()
                {
                    changed = page.insert_text_to_js(runtime, node, other);
                } else {
                    handled = false;
                }
            }
            _ => {
                handled = true;
            }
        }
        self.outcome(page, node, editable, handled, changed)
    }

    fn notify_input(
        &self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        input_type: &str,
        data: &str,
    ) {
        let value = page.dom.value(node).unwrap_or_default();
        let event = Event::new("input")
            .with_bubbles(true)
            .with_cancelable(false)
            .with_detail(value)
            .with_input_type(input_type)
            .with_data(data);
        page.forward_dispatched_event_to_js(runtime, node, &event);
    }

    fn outcome(
        &self,
        page: &Page,
        node: NodeId,
        editable: bool,
        handled: bool,
        changed: bool,
    ) -> ImeOutcome {
        ImeOutcome {
            target: Some(node),
            editable,
            composing: page.dom.composition_text(node).is_some(),
            handled,
            changed,
        }
    }
}

