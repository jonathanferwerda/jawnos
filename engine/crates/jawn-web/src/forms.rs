//! Forms basics for `jawn-web` (A2).
//!
//! Form controls keep a small amount of live state (an edited value and a
//! checked flag) over their attributes and text. `form_data` collects a form's
//! named successful controls, `validate_form` checks the basic constraints
//! (`required`, `email`), `submit_form` and `reset_form` dispatch cancelable
//! events first, and `click` applies the default actions for checkboxes,
//! radios, submit and reset buttons. Layout of the controls themselves grows
//! in the forms/focus slice.

use crate::dom::{Dom, NodeId};
use crate::events::Event;

/// The controls a form owns.
pub const FORM_CONTROL_TAGS: &[&str] = &["input", "textarea", "select", "button"];

/// Live state overriding an element's markup defaults.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ElementState {
    pub value: Option<String>,
    pub checked: Option<bool>,
}

/// The data a successful submit would send.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FormSubmission {
    pub action: String,
    pub method: String,
    pub data: Vec<(String, String)>,
}

/// True for `input`, `textarea`, `select` and `button`.
pub fn is_form_control_tag(tag: &str) -> bool {
    FORM_CONTROL_TAGS.contains(&tag)
}

impl Dom {
    pub fn is_form_control(&self, node: NodeId) -> bool {
        self.tag(node).map_or(false, is_form_control_tag)
    }

    /// The `type` of an input (default `text`), lower-cased.
    pub fn input_type(&self, node: NodeId) -> String {
        if self.tag(node) != Some("input") {
            return String::new();
        }
        self.attr(node, "type")
            .unwrap_or("text")
            .to_ascii_lowercase()
    }

    /// The current value of a form control (edited state, else markup default).
    pub fn value(&self, node: NodeId) -> Option<String> {
        if let Some(state) = self.form_state.get(&node) {
            if let Some(value) = &state.value {
                return Some(value.clone());
            }
        }
        match self.tag(node)? {
            "input" => {
                let kind = self.input_type(node);
                if kind == "checkbox" || kind == "radio" {
                    Some(self.attr(node, "value").unwrap_or("on").to_string())
                } else {
                    Some(self.attr(node, "value").unwrap_or("").to_string())
                }
            }
            "textarea" => Some(self.text_content(node)),
            "select" => {
                let options = self.select_options(node);
                for &option in &options {
                    if self.attr(option, "selected").is_some() {
                        return Some(self.option_value(option));
                    }
                }
                options.first().map(|&option| self.option_value(option))
            }
            "option" => Some(self.option_value(node)),
            "button" => Some(
                self.attr(node, "value")
                    .map(|value| value.to_string())
                    .unwrap_or_else(|| self.text_content(node)),
            ),
            _ => None,
        }
    }

    pub fn option_value(&self, option: NodeId) -> String {
        self.attr(option, "value")
            .map(|value| value.to_string())
            .unwrap_or_else(|| self.text_content(option))
    }

    pub fn select_options(&self, select: NodeId) -> Vec<NodeId> {
        self.descendants(select)
            .into_iter()
            .filter(|&node| self.tag(node) == Some("option"))
            .collect()
    }

    /// Set a control's edited value; markup attributes stay untouched.
    pub fn set_value(&mut self, node: NodeId, value: impl Into<String>) -> bool {
        if self.value(node).is_none() {
            return false;
        }
        let value = value.into();
        let changed = self.value(node).as_deref() != Some(value.as_str());
        self.form_state.entry(node).or_default().value = Some(value);
        if changed {
            self.invalidate_layout();
        }
        changed
    }

    /// Whether a checkbox or radio is checked (edited state, else `checked`).
    pub fn checked(&self, node: NodeId) -> bool {
        if let Some(state) = self.form_state.get(&node) {
            if let Some(checked) = state.checked {
                return checked;
            }
        }
        self.attr(node, "checked").is_some()
    }

    /// Set a checkbox/radio's checked state; checking a radio clears its group.
    pub fn set_checked(&mut self, node: NodeId, checked: bool) -> bool {
        if self.tag(node) != Some("input") {
            return false;
        }
        let kind = self.input_type(node);
        if kind != "checkbox" && kind != "radio" {
            return false;
        }
        let before = self.checked(node);
        if kind == "radio" && checked {
            let group = self.radio_group(node);
            for other in group {
                if other != node && self.checked(other) {
                    self.form_state.entry(other).or_default().checked = Some(false);
                }
            }
        }
        self.form_state.entry(node).or_default().checked = Some(checked);
        if before != checked {
            self.invalidate_layout();
        }
        before != checked
    }

    fn radio_group(&self, node: NodeId) -> Vec<NodeId> {
        let Some(name) = self.attr(node, "name") else {
            return vec![node];
        };
        if name.is_empty() {
            return vec![node];
        }
        let scope = self.form_owner(node);
        self.elements_by_tag_name("input")
            .into_iter()
            .filter(|&other| {
                other == node
                    || (self.input_type(other) == "radio"
                        && self.attr(other, "name") == Some(name)
                        && self.form_owner(other) == scope)
            })
            .collect()
    }

    /// The form that owns a control: its `form` attribute or nearest `form`.
    pub fn form_owner(&self, node: NodeId) -> Option<NodeId> {
        if let Some(form_id) = self.attr(node, "form") {
            let target = self.get_element_by_id(form_id)?;
            return if self.tag(target) == Some("form") {
                Some(target)
            } else {
                None
            };
        }
        self.ancestors(node)
            .into_iter()
            .find(|&ancestor| self.tag(ancestor) == Some("form"))
    }

    /// The controls owned by `form`, in document order.
    pub fn form_elements(&self, form: NodeId) -> Vec<NodeId> {
        if self.tag(form) != Some("form") {
            return Vec::new();
        }
        self.elements_by_tag_name("*")
            .into_iter()
            .filter(|&node| {
                is_form_control_tag(self.tag(node).unwrap_or(""))
                    && self.form_owner(node) == Some(form)
            })
            .collect()
    }

    /// The successful named controls and values of `form`.
    pub fn form_data(&self, form: NodeId) -> Vec<(String, String)> {
        let mut out = Vec::new();
        for control in self.form_elements(form) {
            if self.has_attr(control, "disabled") {
                continue;
            }
            let Some(name) = self.attr(control, "name") else {
                continue;
            };
            if name.is_empty() {
                continue;
            }
            let tag = self.tag(control).unwrap_or("");
            let kind = self.input_type(control);
            if tag == "button"
                || (tag == "input"
                    && matches!(kind.as_str(), "submit" | "reset" | "button" | "image"))
            {
                continue;
            }
            if tag == "input" && (kind == "checkbox" || kind == "radio") && !self.checked(control)
            {
                continue;
            }
            if let Some(value) = self.value(control) {
                out.push((name.to_string(), value));
            }
        }
        out
    }

    /// Controls that fail the basic constraints (`required`, `email`).
    pub fn validate_form(&self, form: NodeId) -> Vec<NodeId> {
        let mut invalid = Vec::new();
        for control in self.form_elements(form) {
            if !self.control_is_valid(control) {
                invalid.push(control);
            }
        }
        invalid
    }

    fn control_is_valid(&self, control: NodeId) -> bool {
        let tag = self.tag(control).unwrap_or("");
        let kind = self.input_type(control);
        if tag == "button" {
            return true;
        }
        let value = self.value(control).unwrap_or_default();
        let required = self.has_attr(control, "required");
        if required {
            let empty = if tag == "input" && (kind == "checkbox" || kind == "radio") {
                !self.checked(control)
            } else {
                value.trim().is_empty()
            };
            if empty {
                return false;
            }
        }
        if tag == "input" && kind == "email" && !value.trim().is_empty() {
            return value.contains('@');
        }
        true
    }

    /// Submit a form: validate, dispatch a cancelable `submit`, then return
    /// the submission data unless a listener prevented the default.
    pub fn submit_form(&mut self, form: NodeId) -> Option<FormSubmission> {
        if self.tag(form) != Some("form") {
            return None;
        }
        if !self.validate_form(form).is_empty() {
            return None;
        }
        let event = self.dispatch_event(
            form,
            Event::new("submit").with_bubbles(true).with_cancelable(true),
        );
        if event.default_prevented {
            return None;
        }
        Some(FormSubmission {
            action: self.attr(form, "action").unwrap_or("").to_string(),
            method: self
                .attr(form, "method")
                .unwrap_or("get")
                .to_ascii_lowercase(),
            data: self.form_data(form),
        })
    }

    /// Reset a form's controls: dispatch a cancelable `reset`, then drop the
    /// edited state back to the markup defaults.
    pub fn reset_form(&mut self, form: NodeId) -> bool {
        if self.tag(form) != Some("form") {
            return false;
        }
        let event = self.dispatch_event(
            form,
            Event::new("reset").with_bubbles(true).with_cancelable(true),
        );
        if event.default_prevented {
            return false;
        }
        let subtree = self.descendants(form);
        let mut changed = false;
        for node in subtree {
            if self.form_state.remove(&node).is_some() {
                changed = true;
            }
        }
        if changed {
            self.invalidate_layout();
        }
        true
    }

    /// Dispatch `click` on `node` and apply the default action when not
    /// prevented: toggle a checkbox/radio, submit or reset its form.
    pub fn click(&mut self, node: NodeId) -> Event {
        let event = self.dispatch_event(node, Event::new("click"));
        if event.default_prevented {
            return event;
        }
        let tag = self.tag(node).unwrap_or("");
        match tag {
            "input" => {
                let kind = self.input_type(node);
                match kind.as_str() {
                    "checkbox" => {
                        let next = !self.checked(node);
                        self.set_checked(node, next);
                    }
                    "radio" => {
                        self.set_checked(node, true);
                    }
                    "submit" | "image" => {
                        if let Some(form) = self.form_owner(node) {
                            self.submit_form(form);
                        }
                    }
                    "reset" => {
                        if let Some(form) = self.form_owner(node) {
                            self.reset_form(form);
                        }
                    }
                    _ => {}
                }
            }
            "button" => {
                let kind = self
                    .attr(node, "type")
                    .unwrap_or("submit")
                    .to_ascii_lowercase();
                if let Some(form) = self.form_owner(node) {
                    if kind == "reset" {
                        self.reset_form(form);
                    } else if kind.is_empty() || kind == "submit" {
                        self.submit_form(form);
                    }
                }
            }
            _ => {}
        }
        event
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::rc::Rc;

    use super::*;
    use crate::dom::Dom;

    #[test]
    fn form_data_collects_named_successful_controls() {
        let dom = Dom::parse(
            "<form id=\"f\" action=\"/save\" method=\"POST\">\
               <input name=\"title\" value=\"Hello\">\
               <input name=\"done\" type=\"checkbox\" checked>\
               <input name=\"off\" type=\"checkbox\">\
               <input name=\"skip\" disabled value=\"x\">\
               <textarea name=\"body\">Line</textarea>\
               <select name=\"colour\"><option value=\"r\">Red</option><option value=\"g\" selected>Green</option></select>\
               <button name=\"go\" type=\"submit\">Go</button>\
             </form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let data = dom.form_data(form);
        assert_eq!(
            data,
            vec![
                ("title".to_string(), "Hello".to_string()),
                ("done".to_string(), "on".to_string()),
                ("body".to_string(), "Line".to_string()),
                ("colour".to_string(), "g".to_string()),
            ]
        );
    }

    #[test]
    fn set_value_and_reset_restore_markup_defaults() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"t\" name=\"t\" value=\"old\"><input id=\"c\" type=\"checkbox\" name=\"c\"></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let input = dom.get_element_by_id("t").unwrap();
        let checkbox = dom.get_element_by_id("c").unwrap();
        assert!(dom.set_value(input, "new"));
        assert_eq!(dom.value(input), Some("new".to_string()));
        assert!(dom.set_checked(checkbox, true));
        assert_eq!(
            dom.form_data(form),
            vec![
                ("t".to_string(), "new".to_string()),
                ("c".to_string(), "on".to_string())
            ]
        );
        assert!(dom.reset_form(form));
        assert_eq!(dom.value(input), Some("old".to_string()));
        assert!(!dom.checked(checkbox));
    }

    #[test]
    fn validation_blocks_submit_and_submit_event_can_cancel() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/in\"><input id=\"email\" name=\"email\" type=\"email\" required><button id=\"go\">Go</button></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let email = dom.get_element_by_id("email").unwrap();
        let _go = dom.get_element_by_id("go").unwrap();
        assert_eq!(dom.validate_form(form), vec![email]);
        assert!(dom.submit_form(form).is_none(), "empty required field");
        dom.set_value(email, "not-an-address");
        assert!(dom.submit_form(form).is_none(), "bad email");
        dom.set_value(email, "a@b.c");
        assert_eq!(
            dom.submit_form(form).unwrap(),
            FormSubmission {
                action: "/in".to_string(),
                method: "get".to_string(),
                data: vec![("email".to_string(), "a@b.c".to_string())],
            }
        );
        let blocked = Rc::new(RefCell::new(false));
        let blocked_flag = blocked.clone();
        dom.add_event_listener(form, "submit", false, move |event, _| {
            event.prevent_default();
            *blocked_flag.borrow_mut() = true;
        });
        assert!(dom.submit_form(form).is_none());
        assert!(*blocked.borrow());
    }

    #[test]
    fn click_applies_checkbox_radio_submit_and_reset_defaults() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/save\">\
               <input id=\"r1\" type=\"radio\" name=\"pick\" value=\"one\" checked>\
               <input id=\"r2\" type=\"radio\" name=\"pick\" value=\"two\">\
               <input id=\"ok\" type=\"checkbox\" name=\"ok\">\
               <button id=\"go\" type=\"submit\">Go</button>\
               <button id=\"clear\" type=\"reset\">Clear</button>\
             </form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let r1 = dom.get_element_by_id("r1").unwrap();
        let r2 = dom.get_element_by_id("r2").unwrap();
        let ok = dom.get_element_by_id("ok").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let clear = dom.get_element_by_id("clear").unwrap();

        dom.click(ok);
        assert!(dom.checked(ok));
        dom.click(r2);
        assert!(dom.checked(r2) && !dom.checked(r1));

        let submitted = Rc::new(RefCell::new(0usize));
        let submitted_count = submitted.clone();
        dom.add_event_listener(form, "submit", true, move |_, _| {
            *submitted_count.borrow_mut() += 1;
        });
        dom.click(go);
        assert_eq!(*submitted.borrow(), 1);

        dom.click(clear);
        assert!(!dom.checked(ok));
        assert!(dom.checked(r1) && !dom.checked(r2));

        let blocked = Rc::new(RefCell::new(0usize));
        let blocked_count = blocked.clone();
        dom.add_event_listener(ok, "click", false, move |event, _| {
            *blocked_count.borrow_mut() += 1;
            event.prevent_default();
        });
        dom.click(ok);
        assert!(!dom.checked(ok), "preventDefault keeps the checkbox unchecked");
        assert_eq!(*blocked.borrow(), 1);
    }

    #[test]
    fn form_attribute_associates_a_control_outside_the_form() {
        let dom = Dom::parse(
            "<form id=\"f\"><input id=\"in\" name=\"in\" value=\"1\"></form><input id=\"out\" name=\"out\" form=\"f\" value=\"2\">",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let out = dom.get_element_by_id("out").unwrap();
        assert_eq!(dom.form_owner(out), Some(form));
        assert_eq!(dom.form_elements(form).len(), 2);
        assert_eq!(
            dom.form_data(form),
            vec![
                ("in".to_string(), "1".to_string()),
                ("out".to_string(), "2".to_string())
            ]
        );
    }
}
