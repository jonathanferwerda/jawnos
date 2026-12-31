//! Forms basics for `jawn-web` (A2).
//!
//! Form controls keep a small amount of live state (an edited value, checked
//! flag, or a multiple-select value list) over their attributes and text.
//! `form_data` collects a form's named successful controls, `validate_form`
//! checks the basic constraints (`required`, `email`, `pattern`,
//! `minlength`/`maxlength`, number `min`/`max`), `submit_form` and `reset_form`
//! dispatch cancelable events first, and `click` applies the default actions
//! for checkboxes, radios, labels, submit and reset buttons. Editable controls
//! keep a selection/caret and an IME preedit buffer: `insert_text`,
//! `delete_backward`/`delete_forward` and the `composition_*` calls dispatch
//! `beforeinput`/`input` and `compositionstart`/`compositionupdate`/
//! `compositionend` like a host text field. `key_down`/`key_up` carry key
//! and modifier fields and apply caret, edit, commit and Tab-focus defaults.
//! Constraint validation reports a `ValidityState` (`validity`, step/range/
//! url/email checks, `set_custom_validity`) and `check_validity`/
//! `report_validity` dispatch non-bubbling `invalid` events. `submit_form_with`
//! honours submitter overrides and `enctype`/`target`, and `FormSubmission`
//! encodes urlencoded, multipart and text/plain request bodies. Input edits
//! carry `InputEvent.inputType`/`data` on their `beforeinput`/`input` events.

use crate::dom::{Dom, NodeId, DOCUMENT};
use crate::events::{Event, Modifiers};
use crate::layout::ElementBox;

/// The controls a form owns.
pub const FORM_CONTROL_TAGS: &[&str] = &["input", "textarea", "select", "button"];

/// A control's selection range in characters; the caret is an empty range.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Selection {
    pub start: usize,
    pub end: usize,
}

impl Selection {
    pub fn caret(position: usize) -> Selection {
        Selection {
            start: position,
            end: position,
        }
    }

    /// A range with its ends ordered, as text selection reports them.
    pub fn range(start: usize, end: usize) -> Selection {
        if start <= end {
            Selection { start, end }
        } else {
            Selection {
                start: end,
                end: start,
            }
        }
    }

    pub fn is_caret(&self) -> bool {
        self.start == self.end
    }
}

/// Per-control constraint validation flags (the DOM `ValidityState`).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ValidityState {
    pub value_missing: bool,
    pub type_mismatch: bool,
    pub pattern_mismatch: bool,
    pub too_long: bool,
    pub too_short: bool,
    pub range_underflow: bool,
    pub range_overflow: bool,
    pub step_mismatch: bool,
    pub bad_input: bool,
    pub custom_error: bool,
}

impl ValidityState {
    pub fn valid(&self) -> bool {
        !(self.value_missing
            || self.type_mismatch
            || self.pattern_mismatch
            || self.too_long
            || self.too_short
            || self.range_underflow
            || self.range_overflow
            || self.step_mismatch
            || self.bad_input
            || self.custom_error)
    }
}

/// Live state overriding an element's markup defaults.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ElementState {
    pub value: Option<String>,
    pub checked: Option<bool>,
    /// Selected option values for a `<select multiple>`.
    pub values: Option<Vec<String>>,
    /// Selected names for an `<input type="file">` (host-provided, no real path).
    pub files: Option<Vec<String>>,
    /// True after a user edit until the pending `change` event commits.
    pub dirty: bool,
    /// The caret or selected range inside a text-entry control.
    pub selection: Option<Selection>,
    /// Pending IME preedit text while a composition is active.
    pub composition: Option<String>,
    /// The message supplied by `set_custom_validity` (cleared on reset).
    pub custom_validity: Option<String>,
}

/// The default form submission encoding.
pub const DEFAULT_ENCTYPE: &str = "application/x-www-form-urlencoded";

/// The data a successful submit would send.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FormSubmission {
    pub action: String,
    pub method: String,
    /// Lower-cased `enctype` (`application/x-www-form-urlencoded` default).
    pub enctype: String,
    /// `formtarget`/`target` navigation target, empty when unset.
    pub target: String,
    pub data: Vec<(String, String)>,
}

impl FormSubmission {
    /// The `Content-Type` for this submission, with the boundary when multipart.
    pub fn content_type(&self, boundary: &str) -> String {
        if self.enctype == "multipart/form-data" {
            format!("multipart/form-data; boundary={}", boundary)
        } else {
            self.enctype.clone()
        }
    }

    /// Encode the request body for the active `enctype`.
    pub fn encode(&self, boundary: &str) -> String {
        match self.enctype.as_str() {
            "multipart/form-data" => self.to_multipart(boundary),
            "text/plain" => self.to_text_plain(),
            _ => self.to_urlencoded(),
        }
    }

    /// `application/x-www-form-urlencoded` body.
    pub fn to_urlencoded(&self) -> String {
        self.data
            .iter()
            .map(|(name, value)| {
                format!("{}={}", form_url_encode(name), form_url_encode(value))
            })
            .collect::<Vec<_>>()
            .join("&")
    }

    /// `text/plain` body: one `name=value` line per entry.
    pub fn to_text_plain(&self) -> String {
        let mut out = String::new();
        for (name, value) in &self.data {
            out.push_str(name);
            out.push('=');
            out.push_str(value);
            out.push_str("\r\n");
        }
        out
    }

    /// `multipart/form-data` body with the given boundary.
    pub fn to_multipart(&self, boundary: &str) -> String {
        let mut out = String::new();
        for (name, value) in &self.data {
            out.push_str("--");
            out.push_str(boundary);
            out.push_str("\r\nContent-Disposition: form-data; name=\"");
            out.push_str(&multipart_escape(name));
            out.push_str("\"\r\n\r\n");
            out.push_str(value);
            out.push_str("\r\n");
        }
        out.push_str("--");
        out.push_str(boundary);
        out.push_str("--\r\n");
        out
    }

    /// Build the HTTP request parts: GET/HEAD data is appended to the action
    /// URL as a query string, other methods carry the encoded body and its
    /// content type; a `#fragment` in the action stays last.
    pub fn to_request(&self, boundary: &str) -> SubmissionRequest {
        let method = self.method.to_ascii_uppercase();
        if method == "GET" || method == "HEAD" {
            SubmissionRequest {
                method,
                url: append_query(&self.action, &self.to_urlencoded()),
                content_type: String::new(),
                body: String::new(),
            }
        } else {
            SubmissionRequest {
                method,
                url: self.action.clone(),
                content_type: self.content_type(boundary),
                body: self.encode(boundary),
            }
        }
    }
}

/// A form submission ready for the transport: method, URL and encoded body.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SubmissionRequest {
    pub method: String,
    pub url: String,
    pub content_type: String,
    pub body: String,
}

fn append_query(action: &str, query: &str) -> String {
    if query.is_empty() {
        return action.to_string();
    }
    let (base, fragment) = match action.find('#') {
        Some(index) => (&action[..index], &action[index..]),
        None => (action, ""),
    };
    let separator = if !base.contains('?') {
        "?"
    } else if base.ends_with('?') || base.ends_with('&') {
        ""
    } else {
        "&"
    };
    format!("{}{}{}{}", base, separator, query, fragment)
}

/// An ordered set of name/value pairs (the DOM `FormData` interface).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct FormData {
    entries: Vec<(String, String)>,
}

impl FormData {
    pub fn new() -> FormData {
        FormData::default()
    }

    pub fn from_entries(entries: Vec<(String, String)>) -> FormData {
        FormData { entries }
    }

    /// Append a pair, keeping duplicates (like multiple files or a multi-select).
    pub fn append(&mut self, name: &str, value: &str) {
        self.entries.push((name.to_string(), value.to_string()));
    }

    /// Replace the first value for `name` and drop later duplicates, or append
    /// when the name is absent.
    pub fn set(&mut self, name: &str, value: &str) {
        if let Some(index) = self.entries.iter().position(|(key, _)| key == name) {
            self.entries[index].1 = value.to_string();
            let mut seen = false;
            self.entries.retain(|(key, _)| {
                if key != name {
                    return true;
                }
                if seen {
                    false
                } else {
                    seen = true;
                    true
                }
            });
        } else {
            self.append(name, value);
        }
    }

    pub fn get(&self, name: &str) -> Option<&str> {
        self.entries
            .iter()
            .find(|(key, _)| key == name)
            .map(|(_, value)| value.as_str())
    }

    pub fn get_all(&self, name: &str) -> Vec<&str> {
        self.entries
            .iter()
            .filter(|(key, _)| key == name)
            .map(|(_, value)| value.as_str())
            .collect()
    }

    pub fn has(&self, name: &str) -> bool {
        self.entries.iter().any(|(key, _)| key == name)
    }

    pub fn delete(&mut self, name: &str) -> bool {
        let before = self.entries.len();
        self.entries.retain(|(key, _)| key != name);
        self.entries.len() != before
    }

    pub fn len(&self) -> usize {
        self.entries.len()
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    pub fn entries(&self) -> &[(String, String)] {
        &self.entries
    }

    pub fn into_entries(self) -> Vec<(String, String)> {
        self.entries
    }

    /// `application/x-www-form-urlencoded` encoding of the entries.
    pub fn to_urlencoded(&self) -> String {
        self.entries
            .iter()
            .map(|(name, value)| {
                format!("{}={}", form_url_encode(name), form_url_encode(value))
            })
            .collect::<Vec<_>>()
            .join("&")
    }
}

fn form_url_encode(text: &str) -> String {
    let mut out = String::new();
    for &byte in text.as_bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'*' | b'-' | b'.' | b'_') {
            out.push(byte as char);
        } else if byte == b' ' {
            out.push('+');
        } else {
            out.push_str(&format!("%{:02X}", byte));
        }
    }
    out
}

fn multipart_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("%22"),
            '\r' => out.push_str("%0D"),
            '\n' => out.push_str("%0A"),
            other => out.push(other),
        }
    }
    out
}

/// True for `input`, `textarea`, `select` and `button`.
pub fn is_form_control_tag(tag: &str) -> bool {
    FORM_CONTROL_TAGS.contains(&tag)
}

impl Dom {
    pub fn is_form_control(&self, node: NodeId) -> bool {
        self.tag(node).map_or(false, is_form_control_tag)
    }

    /// True when the control is disabled directly, inside a disabled
    /// `<fieldset>` (except its first `<legend>` child's subtree), or an
    /// `<option>` inside a disabled `<optgroup>`.
    pub fn is_disabled(&self, node: NodeId) -> bool {
        if self.has_attr(node, "disabled") {
            return true;
        }
        if self.tag(node) == Some("option")
            && self.ancestors(node).into_iter().any(|ancestor| {
                self.tag(ancestor) == Some("optgroup") && self.has_attr(ancestor, "disabled")
            })
        {
            return true;
        }
        for ancestor in self.ancestors(node) {
            if self.tag(ancestor) == Some("fieldset") && self.has_attr(ancestor, "disabled") {
                if let Some(legend) = self.first_legend(ancestor) {
                    if self.contains(legend, node) {
                        continue;
                    }
                }
                return true;
            }
        }
        false
    }

    fn first_legend(&self, fieldset: NodeId) -> Option<NodeId> {
        self.children(fieldset)
            .iter()
            .copied()
            .find(|&child| self.tag(child) == Some("legend"))
    }

    /// The associated `<label>` elements for a control, in document order
    /// (`label[for]` matching its id or an ancestor label).
    pub fn labels(&self, node: NodeId) -> Vec<NodeId> {
        let id = self.attr(node, "id").map(str::to_string);
        self.elements_by_tag_name("label")
            .into_iter()
            .filter(|&label| {
                self.contains(label, node)
                    || match (id.as_deref(), self.attr(label, "for")) {
                        (Some(id), Some(target)) => id == target,
                        _ => false,
                    }
            })
            .collect()
    }

    /// The markup default value of a control (ignoring live edits).
    pub fn default_value(&self, node: NodeId) -> String {
        match self.tag(node) {
            Some("input") => self.attr(node, "value").unwrap_or("").to_string(),
            Some("textarea") => self.text_content(node),
            Some("option") => self.option_value(node),
            Some("button") => self
                .attr(node, "value")
                .map(str::to_string)
                .unwrap_or_else(|| self.text_content(node)),
            _ => self.text_content(node),
        }
    }

    /// Whether a checkbox/radio has the `checked` attribute (its default).
    pub fn default_checked(&self, node: NodeId) -> bool {
        self.has_attr(node, "checked")
    }

    /// Step a numeric/range input up by `steps` step units (default 1),
    /// aligned to `min` and clamped to `min`/`max`; edits with input/change.
    pub fn step_up(&mut self, node: NodeId, steps: i32) -> bool {
        self.step_input(node, steps)
    }

    /// Step a numeric/range input down by `steps` step units.
    pub fn step_down(&mut self, node: NodeId, steps: i32) -> bool {
        self.step_input(node, -steps)
    }

    fn step_input(&mut self, node: NodeId, steps: i32) -> bool {
        if self.is_disabled(node) || self.tag(node) != Some("input") {
            return false;
        }
        let kind = self.input_type(node);
        if !matches!(kind.as_str(), "number" | "range") {
            return false;
        }
        let min = self
            .attr(node, "min")
            .and_then(|value| value.trim().parse::<f64>().ok());
        let max = self
            .attr(node, "max")
            .and_then(|value| value.trim().parse::<f64>().ok());
        let step = self
            .attr(node, "step")
            .and_then(|value| value.trim().parse::<f64>().ok())
            .filter(|value| *value > 0.0)
            .unwrap_or(1.0);
        let base = min.unwrap_or(0.0);
        let current = self
            .value(node)
            .and_then(|value| value.trim().parse::<f64>().ok())
            .unwrap_or(base);
        let index = ((current - base) / step).floor();
        let mut next = base + (index + steps as f64) * step;
        if let Some(min) = min {
            next = next.max(min);
        }
        if let Some(max) = max {
            next = next.min(max);
        }
        let rounded = (next * 1_000_000.0).round() / 1_000_000.0;
        let text = if (rounded.fract()).abs() < f64::EPSILON {
            format!("{}", rounded as i64)
        } else {
            format!("{}", rounded)
        };
        self.edit_value(node, text)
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
    /// A `contenteditable` host reports its live text content.
    pub fn value(&self, node: NodeId) -> Option<String> {
        if !self.is_form_control(node)
            && self.tag(node) != Some("option")
            && self.contenteditable_host(node) == Some(node)
        {
            return Some(self.text_content(node));
        }
        if let Some(state) = self.form_state.get(&node) {
            if let Some(values) = &state.values {
                if let Some(first) = values.first() {
                    return Some(first.clone());
                }
            }
            if let Some(value) = &state.value {
                return Some(value.clone());
            }
        }
        match self.tag(node)? {
            "input" => {
                let kind = self.input_type(node);
                if kind == "file" {
                    Some(self.files(node).join(", "))
                } else if kind == "checkbox" || kind == "radio" {
                    Some(self.attr(node, "value").unwrap_or("on").to_string())
                } else {
                    Some(self.attr(node, "value").unwrap_or("").to_string())
                }
            }
            "textarea" => Some(self.text_content(node)),
            "select" => self.selected_values(node).into_iter().next(),
            "option" => Some(self.option_value(node)),
            "button" => Some(
                self.attr(node, "value")
                    .map(|value| value.to_string())
                    .unwrap_or_else(|| self.text_content(node)),
            ),
            _ => None,
        }
    }

    pub fn is_multiple_select(&self, node: NodeId) -> bool {
        self.tag(node) == Some("select") && self.has_attr(node, "multiple")
    }

    /// All selected option values of a select (one for a single select).
    pub fn selected_values(&self, select: NodeId) -> Vec<String> {
        if self.tag(select) != Some("select") {
            return Vec::new();
        }
        if let Some(state) = self.form_state.get(&select) {
            if let Some(values) = &state.values {
                return values.clone();
            }
            if let Some(value) = &state.value {
                return vec![value.clone()];
            }
        }
        let multiple = self.is_multiple_select(select);
        let options = self.select_options(select);
        let mut out = Vec::new();
        for &option in &options {
            if self.attr(option, "selected").is_some() {
                out.push(self.option_value(option));
            }
        }
        if !multiple && out.is_empty() {
            if let Some(&first) = options.iter().find(|&&option| !self.is_disabled(option)) {
                out.push(self.option_value(first));
            }
        }
        out
    }

    /// Set the selected option values of a select; markup attributes stay untouched.
    pub fn set_selected_values(&mut self, select: NodeId, values: &[&str]) -> bool {
        if self.tag(select) != Some("select") {
            return false;
        }
        let multiple = self.is_multiple_select(select);
        let before = self.selected_values(select);
        let wanted: Vec<String> = values.iter().map(|value| value.to_string()).collect();
        let changed = before != wanted;
        let state = self.form_state.entry(select).or_default();
        if multiple {
            state.values = Some(wanted);
            state.value = None;
        } else if wanted.is_empty() {
            state.values = Some(Vec::new());
            state.value = None;
        } else {
            state.value = wanted.into_iter().next();
            state.values = None;
        }
        state.dirty = false;
        if changed {
            // Selected-option state is baked into the snapshot selectors
            // match on (`:checked`, `[value="..."]`), so a layout-only
            // invalidation would leave cached styles stale.
            self.invalidate_all();
        }
        changed
    }

    /// The selected file names of an `<input type="file">`.
    pub fn files(&self, node: NodeId) -> Vec<String> {
        if self.tag(node) != Some("input") || self.input_type(node) != "file" {
            return Vec::new();
        }
        self.form_state
            .get(&node)
            .and_then(|state| state.files.clone())
            .unwrap_or_default()
    }

    /// Host file-picker result: store the chosen names and dispatch bubbling
    /// `input` and `change` events when the selection changed.
    pub fn set_files(&mut self, node: NodeId, names: &[&str]) -> bool {
        if self.tag(node) != Some("input") || self.input_type(node) != "file" {
            return false;
        }
        let before = self.files(node);
        let wanted: Vec<String> = names.iter().map(|name| name.to_string()).collect();
        let changed = before != wanted;
        {
            let state = self.form_state.entry(node).or_default();
            state.files = Some(wanted);
            state.dirty = false;
        }
        if changed {
            self.invalidate_all();
            let detail = self.files(node).join(", ");
            self.dispatch_value_event(node, "input", &detail);
            self.dispatch_value_event(node, "change", &detail);
        }
        changed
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

    /// The index (in `select_options`) of the first selected option.
    pub fn selected_index(&self, select: NodeId) -> Option<usize> {
        if self.tag(select) != Some("select") {
            return None;
        }
        let selected = self.selected_values(select).into_iter().next()?;
        self.select_options(select)
            .into_iter()
            .position(|option| self.option_value(option) == selected)
    }

    /// Select a single select's option by its index in `select_options`;
    /// `None` clears the selection. Disabled and out-of-range options are refused.
    pub fn set_selected_index(&mut self, select: NodeId, index: Option<usize>) -> bool {
        if self.tag(select) != Some("select") || self.is_multiple_select(select) {
            return false;
        }
        match index {
            None => self.set_selected_values(select, &[]),
            Some(index) => {
                let Some(&option) = self.select_options(select).get(index) else {
                    return false;
                };
                if self.is_disabled(option) {
                    return false;
                }
                let value = self.option_value(option);
                self.set_selected_values(select, &[value.as_str()])
            }
        }
    }

    /// Set a control's edited value; markup attributes stay untouched. On a
    /// `contenteditable` host this replaces its text content.
    pub fn set_value(&mut self, node: NodeId, value: impl Into<String>) -> bool {
        let content_host = !self.is_form_control(node)
            && self.tag(node) != Some("option")
            && self.contenteditable_host(node) == Some(node);
        if !self.is_form_control(node) && self.tag(node) != Some("option") && !content_host {
            return false;
        }
        if self.tag(node) == Some("input") && self.input_type(node) == "file" {
            return false;
        }
        let value = value.into();
        if content_host {
            let changed = self.text_content(node) != value;
            if changed {
                let _ = self.set_text_content(node, &value);
                if let Some(state) = self.form_state.get_mut(&node) {
                    state.value = None;
                    state.dirty = false;
                }
            }
            return changed;
        }
        if self.tag(node) == Some("select") {
            if self.is_multiple_select(node) {
                return self.set_selected_values(node, &[value.as_str()]);
            }
            let changed = self.value(node).as_deref() != Some(value.as_str());
            let state = self.form_state.entry(node).or_default();
            state.value = Some(value);
            state.values = None;
            state.dirty = false;
            if changed {
                self.invalidate_all();
            }
            return changed;
        }
        let changed = self.value(node).as_deref() != Some(value.as_str());
        let state = self.form_state.entry(node).or_default();
        state.value = Some(value);
        state.dirty = false;
        if changed {
            // The live value is baked into snapshot attributes that
            // `:valid`/`:placeholder-shown`/`[value=...]` match on; cached
            // computed styles must be dropped, not just layout.
            self.invalidate_all();
        }
        changed
    }

    /// Apply a user edit: update the value, dispatch a bubbling `input` event
    /// and mark the control for a `change` on blur or `commit_value`. Selects
    /// dispatch `input` and `change` immediately.
    pub fn edit_value(&mut self, node: NodeId, value: impl Into<String>) -> bool {
        let value = value.into();
        if self.tag(node) == Some("select") {
            if self.is_multiple_select(node) {
                return self.edit_selected_values(node, &[value.as_str()]);
            }
            let changed = self.set_value(node, value.clone());
            if changed {
                self.dispatch_value_event(node, "input", &value);
                self.dispatch_value_event(node, "change", &value);
            }
            return changed;
        }
        if self.tag(node) == Some("input") && self.input_type(node) == "file" {
            return false;
        }
        self.apply_user_value(node, value, None, None)
    }

    fn apply_user_value(
        &mut self,
        node: NodeId,
        value: String,
        input_type: Option<&str>,
        data: Option<&str>,
    ) -> bool {
        let changed = self.set_value(node, value.clone());
        if changed {
            if self.is_form_control(node) {
                if let Some(state) = self.form_state.get_mut(&node) {
                    state.dirty = true;
                }
            }
            let mut event = Event::new("input")
                .with_bubbles(true)
                .with_cancelable(false)
                .with_detail(value);
            if let Some(input_type) = input_type {
                event = event.with_input_type(input_type);
            }
            if let Some(data) = data {
                event = event.with_data(data);
            }
            self.dispatch_event(node, event);
        }
        changed
    }

    /// Apply a user selection change to a `<select>`: dispatch `input` and
    /// `change` immediately.
    pub fn edit_selected_values(&mut self, select: NodeId, values: &[&str]) -> bool {
        let changed = self.set_selected_values(select, values);
        if changed {
            let detail = self.selected_values(select).join(", ");
            self.dispatch_value_event(select, "input", &detail);
            self.dispatch_value_event(select, "change", &detail);
        }
        changed
    }

    /// Commit a pending user edit: dispatch a bubbling `change` event when
    /// the control is dirty. Blur and form-driven commits call this.
    pub fn commit_value(&mut self, node: NodeId) -> bool {
        if !self.is_form_control(node) {
            return false;
        }
        let Some(state) = self.form_state.get(&node) else {
            return false;
        };
        if !state.dirty {
            return false;
        }
        let detail = self.value(node).unwrap_or_default();
        if let Some(state) = self.form_state.get_mut(&node) {
            state.dirty = false;
        }
        self.dispatch_value_event(node, "change", &detail);
        true
    }

    fn dispatch_value_event(&mut self, node: NodeId, kind: &str, detail: &str) {
        let event = Event::new(kind)
            .with_bubbles(true)
            .with_cancelable(false)
            .with_detail(detail.to_string());
        self.dispatch_event(node, event);
    }

    /// The nearest `contenteditable` host (the element or an ancestor whose
    /// `contenteditable` attribute is empty, `true` or `plaintext-only`); a
    /// nearer `contenteditable="false"` cancels editing.
    pub fn contenteditable_host(&self, node: NodeId) -> Option<NodeId> {
        let mut current = Some(node);
        while let Some(id) = current {
            if self.is_element(id) {
                if let Some(value) = self.attr(id, "contenteditable") {
                    let value = value.trim().to_ascii_lowercase();
                    if value == "false" {
                        return None;
                    }
                    if value.is_empty() || value == "true" || value == "plaintext-only" {
                        return Some(id);
                    }
                }
            }
            current = self.parent(id);
        }
        if self.design_mode {
            return self.body().or_else(|| self.document_element());
        }
        None
    }

    /// True when the element is inside a `contenteditable` host.
    pub fn is_contenteditable(&self, node: NodeId) -> bool {
        self.contenteditable_host(node).is_some() && !self.is_disabled(node)
    }

    /// True for text-entry controls that accept a caret, edits and IME input,
    /// and for a `contenteditable` host.
    pub fn is_text_editable(&self, node: NodeId) -> bool {
        if self.is_disabled(node) || self.has_attr(node, "readonly") {
            return false;
        }
        match self.tag(node) {
            Some("textarea") => true,
            Some("input") => matches!(
                self.input_type(node).as_str(),
                "text" | "search" | "url" | "tel" | "email" | "password" | "number"
            ),
            Some("select") | Some("button") | Some("option") => false,
            _ => self.contenteditable_host(node) == Some(node),
        }
    }

    fn clamp_selection(&self, node: NodeId, len: usize) -> Selection {
        let raw = self
            .form_state
            .get(&node)
            .and_then(|state| state.selection)
            .unwrap_or(Selection::caret(len));
        Selection::range(raw.start.min(len), raw.end.min(len))
    }

    /// The selection range of an editable control; defaults to a caret at the end.
    pub fn selection(&self, node: NodeId) -> Option<Selection> {
        if !self.is_text_editable(node) {
            return None;
        }
        let len = self.value(node).unwrap_or_default().chars().count();
        Some(self.clamp_selection(node, len))
    }

    /// Place the caret or select a character range in an editable control.
    pub fn set_selection(&mut self, node: NodeId, start: usize, end: usize) -> bool {
        if !self.is_text_editable(node) {
            return false;
        }
        let len = self.value(node).unwrap_or_default().chars().count();
        let selection = Selection::range(start.min(len), end.min(len));
        self.form_state.entry(node).or_default().selection = Some(selection);
        true
    }

    /// Select the whole value of an editable control.
    pub fn select_all(&mut self, node: NodeId) -> bool {
        if !self.is_text_editable(node) {
            return false;
        }
        let len = self.value(node).unwrap_or_default().chars().count();
        self.set_selection(node, 0, len)
    }

    /// Select the whole value and dispatch a bubbling, non-cancelable `select`
    /// event on the control; returns whether the selection changed.
    pub fn select(&mut self, node: NodeId) -> bool {
        if !self.is_text_editable(node) {
            return false;
        }
        let value = self.value(node).unwrap_or_default();
        let len = value.chars().count();
        let before = self.clamp_selection(node, len);
        let wanted = Selection::range(0, len);
        if before == wanted {
            return false;
        }
        self.set_selection(node, 0, len);
        self.dispatch_event(
            node,
            Event::new("select")
                .with_bubbles(true)
                .with_cancelable(false)
                .with_detail(value),
        );
        true
    }

    /// Replace the character range `start..end` (clamped and ordered) with
    /// `replacement`, move the caret after it and update the value silently
    /// (no `input`/`beforeinput` events). Returns whether the value changed.
    pub fn set_range_text(
        &mut self,
        node: NodeId,
        replacement: &str,
        start: usize,
        end: usize,
    ) -> bool {
        if !self.is_text_editable(node) {
            return false;
        }
        let value = self.value(node).unwrap_or_default();
        let chars: Vec<char> = value.chars().collect();
        let range = Selection::range(start.min(chars.len()), end.min(chars.len()));
        let mut next: String = chars[..range.start].iter().collect();
        next.push_str(replacement);
        next.extend(chars[range.end..].iter());
        let changed = next != value;
        if changed {
            self.set_value(node, next);
        }
        let caret = range.start + replacement.chars().count();
        self.set_selection(node, caret, caret);
        changed
    }

    /// Replace the selection (or insert at the caret) as a user edit: dispatch
    /// a cancelable `beforeinput`, update the value, dispatch `input` and move
    /// the caret after the inserted text.
    pub fn insert_text(&mut self, node: NodeId, text: &str) -> bool {
        self.insert_text_with(node, text, "insertText")
    }

    fn insert_text_with(&mut self, node: NodeId, text: &str, input_type: &str) -> bool {
        if !self.is_text_editable(node) || text.is_empty() {
            return false;
        }
        let value = self.value(node).unwrap_or_default();
        let chars: Vec<char> = value.chars().collect();
        let selection = self.clamp_selection(node, chars.len());
        let mut inserted = text.to_string();
        let maxlength_applies = match self.tag(node) {
            Some("textarea") => true,
            Some("input") => matches!(
                self.input_type(node).as_str(),
                "text" | "search" | "url" | "tel" | "email" | "password"
            ),
            _ => false,
        };
        if maxlength_applies {
            if let Some(max) = self
                .attr(node, "maxlength")
                .and_then(|value| value.trim().parse::<usize>().ok())
            {
                let selected = selection.end - selection.start;
                let remaining = max.saturating_sub(chars.len() - selected);
                if remaining == 0 {
                    return false;
                }
                if inserted.chars().count() > remaining {
                    inserted = inserted.chars().take(remaining).collect();
                }
            }
        }
        let before = Event::new("beforeinput")
            .with_bubbles(true)
            .with_cancelable(true)
            .with_detail(input_type)
            .with_input_type(input_type)
            .with_data(inserted.clone());
        if self.dispatch_event(node, before).default_prevented {
            return false;
        }
        let mut next: String = chars[..selection.start].iter().collect();
        next.push_str(&inserted);
        next.extend(chars[selection.end..].iter());
        let caret = selection.start + inserted.chars().count();
        let changed = self.apply_user_value(node, next, Some(input_type), Some(inserted.as_str()));
        if let Some(state) = self.form_state.get_mut(&node) {
            state.selection = Some(Selection::caret(caret));
        }
        changed
    }

    /// Delete the selection or one character before the caret.
    pub fn delete_backward(&mut self, node: NodeId) -> bool {
        self.delete_edit(node, "deleteContentBackward", true)
    }

    /// Delete the selection or one character after the caret.
    pub fn delete_forward(&mut self, node: NodeId) -> bool {
        self.delete_edit(node, "deleteContentForward", false)
    }

    fn delete_edit(&mut self, node: NodeId, input_type: &str, backward: bool) -> bool {
        if !self.is_text_editable(node) {
            return false;
        }
        let value = self.value(node).unwrap_or_default();
        let chars: Vec<char> = value.chars().collect();
        let selection = self.clamp_selection(node, chars.len());
        let (start, end, caret) = if !selection.is_caret() {
            (selection.start, selection.end, selection.start)
        } else if backward {
            if selection.start == 0 {
                return false;
            }
            (selection.start - 1, selection.start, selection.start - 1)
        } else {
            if selection.end >= chars.len() {
                return false;
            }
            (selection.end, selection.end + 1, selection.end)
        };
        let before = Event::new("beforeinput")
            .with_bubbles(true)
            .with_cancelable(true)
            .with_detail(input_type)
            .with_input_type(input_type);
        if self.dispatch_event(node, before).default_prevented {
            return false;
        }
        let mut next: String = chars[..start].iter().collect();
        next.extend(chars[end..].iter());
        let changed = self.apply_user_value(node, next, Some(input_type), None);
        if let Some(state) = self.form_state.get_mut(&node) {
            state.selection = Some(Selection::caret(caret));
        }
        changed
    }

    /// Begin an IME composition: dispatch a cancelable `compositionstart` and
    /// keep an empty preedit buffer.
    pub fn composition_start(&mut self, node: NodeId) -> bool {
        if !self.is_text_editable(node) {
            return false;
        }
        let event = Event::new("compositionstart")
            .with_bubbles(true)
            .with_cancelable(true)
            .with_data(String::new());
        if self.dispatch_event(node, event).default_prevented {
            return false;
        }
        self.form_state.entry(node).or_default().composition = Some(String::new());
        true
    }

    /// Update the IME preedit text and dispatch `compositionupdate`.
    pub fn composition_update(&mut self, node: NodeId, text: &str) -> bool {
        let composing = self
            .form_state
            .get(&node)
            .map_or(false, |state| state.composition.is_some());
        if !composing || !self.is_text_editable(node) {
            return false;
        }
        if let Some(state) = self.form_state.get_mut(&node) {
            state.composition = Some(text.to_string());
        }
        self.dispatch_event(
            node,
            Event::new("compositionupdate")
                .with_bubbles(true)
                .with_cancelable(false)
                .with_detail(text.to_string())
                .with_data(text.to_string()),
        );
        true
    }

    /// Commit the IME composition: dispatch `compositionend`, then insert the
    /// committed text at the selection as a user edit (`input`).
    pub fn composition_commit(&mut self, node: NodeId, text: &str) -> bool {
        let composing = self
            .form_state
            .get(&node)
            .map_or(false, |state| state.composition.is_some());
        if !composing || !self.is_text_editable(node) {
            return false;
        }
        if let Some(state) = self.form_state.get_mut(&node) {
            state.composition = None;
        }
        self.dispatch_event(
            node,
            Event::new("compositionend")
                .with_bubbles(true)
                .with_cancelable(false)
                .with_detail(text.to_string())
                .with_data(text.to_string()),
        );
        if !text.is_empty() {
            self.insert_text_with(node, text, "insertCompositionText");
        }
        true
    }

    /// Cancel the IME composition: dispatch `compositionend` with empty data
    /// and leave the value untouched.
    pub fn composition_cancel(&mut self, node: NodeId) -> bool {
        let composing = self
            .form_state
            .get(&node)
            .map_or(false, |state| state.composition.is_some());
        if !composing {
            return false;
        }
        if let Some(state) = self.form_state.get_mut(&node) {
            state.composition = None;
        }
        self.dispatch_event(
            node,
            Event::new("compositionend")
                .with_bubbles(true)
                .with_cancelable(false)
                .with_detail(String::new())
                .with_data(String::new()),
        );
        true
    }

    /// The current IME preedit text, if the control is composing.
    pub fn composition_text(&self, node: NodeId) -> Option<String> {
        self.form_state
            .get(&node)
            .and_then(|state| state.composition.clone())
    }

    /// Insert a line break as a user edit (`beforeinput`/`input` with
    /// `inputType: insertLineBreak`) on an editable control or content host.
    pub fn insert_line_break(&mut self, node: NodeId) -> bool {
        self.insert_text_with(node, "\n", "insertLineBreak")
    }

    /// Apply a basic `document.execCommand` editing command to `node`:
    /// `insertText`, `delete`, `selectAll` or `insertLineBreak`.
    pub fn exec_command(&mut self, node: NodeId, command: &str, value: &str) -> bool {
        match command.to_ascii_lowercase().as_str() {
            "inserttext" => self.insert_text(node, value),
            "delete" => self.delete_backward(node),
            "selectall" => self.select_all(node),
            "insertlinebreak" => self.insert_line_break(node),
            _ => false,
        }
    }

    /// Map a key name or printable character to an edit against the caret.
    fn caret_to(&mut self, node: NodeId, position: usize) -> bool {
        if !self.is_text_editable(node) {
            return false;
        }
        let len = self.value(node).unwrap_or_default().chars().count();
        let position = position.min(len);
        self.set_selection(node, position, position)
    }

    fn step_caret(&mut self, node: NodeId, delta: isize) -> bool {
        if !self.is_text_editable(node) {
            return false;
        }
        let len = self.value(node).unwrap_or_default().chars().count();
        let selection = self.clamp_selection(node, len);
        let position = if delta < 0 {
            selection.start.saturating_sub(1)
        } else {
            (selection.end + 1).min(len)
        };
        self.set_selection(node, position, position)
    }

    /// Dispatch a bubbling, cancelable `keydown` for `key` and run the default
    /// action unless a listener prevented it: caret movement and text editing
    /// in an editable control, `Ctrl+A` select-all, `Tab`/`Shift+Tab` focus
    /// navigation, `Enter` committing the value, `Enter`/Space activating
    /// buttons/checkboxes/radios and printable-character insertion
    /// (`input`/`beforeinput`). `composition_text` suppresses printable
    /// insertion while an IME owns the keys.
    pub fn key_down(&mut self, node: NodeId, key: &str, modifiers: Modifiers) -> Event {
        let event = self.dispatch_event(
            node,
            Event::new("keydown")
                .with_bubbles(true)
                .with_cancelable(true)
                .with_detail(key.to_string())
                .with_key(key.to_string())
                .with_modifiers(modifiers),
        );
        if event.default_prevented || node >= self.len() {
            return event;
        }
        if modifiers.ctrl && key.eq_ignore_ascii_case("a") {
            if self.is_text_editable(node) {
                self.select_all(node);
            }
            return event;
        }
        if modifiers.ctrl || modifiers.alt || modifiers.meta {
            return event;
        }
        match key {
            "Tab" => {
                if modifiers.shift {
                    self.focus_previous();
                } else {
                    self.focus_next();
                }
                return event;
            }
            "Enter" => {
                let tag = self.tag(node).unwrap_or("").to_string();
                let kind = self.input_type(node);
                if tag == "button"
                    || (tag == "input"
                        && matches!(kind.as_str(), "submit" | "reset" | "button" | "image"))
                {
                    self.click(node);
                    return event;
                }
                if self.is_text_editable(node) {
                    if self.contenteditable_host(node) == Some(node)
                        && !self.is_form_control(node)
                    {
                        self.insert_line_break(node);
                        return event;
                    }
                    self.commit_value(node);
                    if tag == "input" {
                        self.implicit_submit(node);
                    }
                }
                return event;
            }
            " " => {
                let tag = self.tag(node).unwrap_or("").to_string();
                let kind = self.input_type(node);
                if tag == "button"
                    || (tag == "input"
                        && matches!(
                            kind.as_str(),
                            "submit" | "reset" | "button" | "checkbox" | "radio"
                        ))
                {
                    self.click(node);
                    return event;
                }
            }
            "Backspace" => {
                self.delete_backward(node);
                return event;
            }
            "Delete" => {
                self.delete_forward(node);
                return event;
            }
            "ArrowLeft" => {
                self.step_caret(node, -1);
                return event;
            }
            "ArrowRight" => {
                self.step_caret(node, 1);
                return event;
            }
            "Home" => {
                self.caret_to(node, 0);
                return event;
            }
            "End" => {
                self.caret_to(node, usize::MAX);
                return event;
            }
            _ => {}
        }
        let mut chars = key.chars();
        if let (Some(ch), None) = (chars.next(), chars.next()) {
            if !ch.is_control()
                && self.is_text_editable(node)
                && self.composition_text(node).is_none()
            {
                let mut text = String::new();
                text.push(ch);
                self.insert_text(node, &text);
            }
        }
        event
    }

    /// Dispatch a bubbling, non-cancelable `keyup` carrying `key`/`modifiers`.
    pub fn key_up(&mut self, node: NodeId, key: &str, modifiers: Modifiers) -> Event {
        self.dispatch_event(
            node,
            Event::new("keyup")
                .with_bubbles(true)
                .with_cancelable(false)
                .with_detail(key.to_string())
                .with_key(key.to_string())
                .with_modifiers(modifiers),
        )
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
        let mut peers_cleared = false;
        if kind == "radio" && checked {
            let group = self.radio_group(node);
            for other in group {
                if other != node && self.checked(other) {
                    self.form_state.entry(other).or_default().checked = Some(false);
                    peers_cleared = true;
                }
            }
        }
        self.form_state.entry(node).or_default().checked = Some(checked);
        if let Some(state) = self.form_state.get_mut(&node) {
            state.dirty = false;
        }
        if before != checked || peers_cleared {
            // `:checked` and group peers are baked into the snapshot the
            // style cache is keyed on; invalidate styles as well as layout.
            self.invalidate_all();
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
            if self.is_disabled(control) {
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
            if tag == "input" && kind == "file" {
                let files = self.files(control);
                if self.has_attr(control, "multiple") {
                    for file in files {
                        out.push((name.to_string(), file));
                    }
                } else if let Some(file) = files.into_iter().next() {
                    out.push((name.to_string(), file));
                }
                continue;
            }
            if tag == "select" && self.is_multiple_select(control) {
                for value in self.selected_values(control) {
                    out.push((name.to_string(), value));
                }
                continue;
            }
            if let Some(value) = self.value(control) {
                out.push((name.to_string(), value));
            }
        }
        out
    }

    /// The successful controls of a form as an ordered `FormData`.
    pub fn form_data_object(&self, form: NodeId) -> FormData {
        self.form_data_object_with(form, None)
    }

    /// As [`Dom::form_data_object`], with an optional submitter's name/value.
    pub fn form_data_object_with(&self, form: NodeId, submitter: Option<NodeId>) -> FormData {
        FormData::from_entries(self.form_data_with(form, submitter))
    }

    /// The successful controls plus the submitter's name/value pair when given.
    pub fn form_data_with(&self, form: NodeId, submitter: Option<NodeId>) -> Vec<(String, String)> {
        self.form_data_with_point(form, submitter, None)
    }

    fn form_data_with_point(
        &self,
        form: NodeId,
        submitter: Option<NodeId>,
        image_point: Option<(i32, i32)>,
    ) -> Vec<(String, String)> {
        let mut data = self.form_data(form);
        if let Some(button) = submitter {
            data.extend(self.submitter_entries(button, image_point));
        }
        data
    }

    /// Controls that fail constraint validation. Disabled and readonly
    /// controls are barred from constraint validation.
    pub fn validate_form(&self, form: NodeId) -> Vec<NodeId> {
        let mut invalid = Vec::new();
        for control in self.form_elements(form) {
            if self.control_validity(control) == Some(false) {
                invalid.push(control);
            }
        }
        invalid
    }

    fn live_validity_state(&self, control: NodeId) -> Option<ValidityState> {
        let tag = self.tag(control)?;
        if !matches!(tag, "input" | "textarea" | "select") {
            return None;
        }
        if self.is_disabled(control) || self.has_attr(control, "readonly") {
            return None;
        }
        if tag == "input"
            && matches!(
                self.input_type(control).as_str(),
                "hidden" | "button" | "submit" | "reset" | "image"
            )
        {
            return None;
        }
        let kind = self.input_type(control);
        let value = self.value(control).unwrap_or_default();
        let checked = self.checked(control);
        let mut state = control_validity_flags(tag, &kind, &value, checked, |name| {
            self.attr(control, name).map(|value| value.to_string())
        });
        if state.value_missing
            && tag == "input"
            && kind == "radio"
            && self.has_attr(control, "required")
        {
            if self
                .radio_group(control)
                .into_iter()
                .any(|other| self.checked(other))
            {
                state.value_missing = false;
            }
        }
        state.custom_error = self
            .form_state
            .get(&control)
            .and_then(|state| state.custom_validity.as_deref())
            .map_or(false, |message| !message.is_empty());
        Some(state)
    }

    /// The full `ValidityState` of a validated control, `None` when the
    /// element is barred from constraint validation or is not a control.
    pub fn validity(&self, control: NodeId) -> Option<ValidityState> {
        self.live_validity_state(control)
    }

    /// Constraint validation state of a control: `None` when the element is
    /// not a validated control (disabled, readonly, button, hidden input, ...).
    pub fn control_validity(&self, control: NodeId) -> Option<bool> {
        self.live_validity_state(control)
            .map(|state| state.valid())
    }

    /// Whether `:in-range`/`:out-of-range` applies to a control: `Some(true)`
    /// in range, `Some(false)` out of range (or a bad numeric input), `None`
    /// when it is not a number/range input with a `min`/`max` bound and value.
    pub fn range_status(&self, control: NodeId) -> Option<bool> {
        let tag = self.tag(control)?;
        let kind = self.input_type(control);
        let value = self.value(control).unwrap_or_default();
        let checked = self.checked(control);
        control_range_status(tag, &kind, &value, checked, |name| {
            self.attr(control, name).map(|value| value.to_string())
        })
    }

    /// Constraint validation state of a form; a form with no controls is valid.
    pub fn form_validity(&self, form: NodeId) -> Option<bool> {
        if self.tag(form) != Some("form") {
            return None;
        }
        Some(self.validate_form(form).is_empty())
    }

    /// The `validationMessage` a control shows when it fails constraint
    /// validation: its custom validity message when one is set, otherwise a
    /// short default naming the first failing flag. Empty when not a control
    /// or when the control is valid.
    pub fn validation_message(&self, node: NodeId) -> String {
        let Some(state) = self.live_validity_state(node) else {
            return String::new();
        };
        if state.valid() {
            return String::new();
        }
        if state.custom_error {
            if let Some(message) = self
                .form_state
                .get(&node)
                .and_then(|state| state.custom_validity.as_deref())
            {
                if !message.is_empty() {
                    return message.to_string();
                }
            }
        }
        let reason = if state.value_missing {
            "Please fill out this field."
        } else if state.type_mismatch {
            "Please enter a valid value."
        } else if state.pattern_mismatch {
            "Please match the requested format."
        } else if state.too_long {
            "Please shorten this text."
        } else if state.too_short {
            "Please lengthen this text."
        } else if state.range_underflow || state.range_overflow || state.step_mismatch {
            "Please enter a valid value in range."
        } else if state.bad_input {
            "Please enter a valid value."
        } else {
            "Please enter a valid value."
        };
        reason.to_string()
    }

    /// `form.submit()`: the submission data for `form` without constraint
    /// validation and without dispatching `submit` (the scripting path).
    pub fn script_submit_form(&self, form: NodeId) -> Option<FormSubmission> {
        if self.tag(form) != Some("form") {
            return None;
        }
        Some(self.build_submission(form, None, None))
    }

    /// Set (or clear with an empty message) a control's custom validity error.
    /// Returns whether the stored message changed and marks the page dirty.
    pub fn set_custom_validity(&mut self, node: NodeId, message: &str) -> bool {
        if !self.is_form_control(node) {
            return false;
        }
        let wanted = if message.is_empty() {
            None
        } else {
            Some(message.to_string())
        };
        let state = self.form_state.entry(node).or_default();
        let changed = state.custom_validity != wanted;
        state.custom_validity = wanted;
        if changed {
            self.invalidate_all();
        }
        changed
    }

    fn dispatch_invalid(&mut self, control: NodeId) {
        self.dispatch_event(
            control,
            Event::new("invalid")
                .with_bubbles(false)
                .with_cancelable(true),
        );
    }

    /// `checkValidity`: a control checks itself; a form checks every control.
    /// Each invalid control receives a non-bubbling cancelable `invalid` event.
    pub fn check_validity(&mut self, node: NodeId) -> bool {
        if self.tag(node) == Some("form") {
            let invalid = self.validate_form(node);
            let valid = invalid.is_empty();
            for control in invalid {
                self.dispatch_invalid(control);
            }
            return valid;
        }
        match self.control_validity(node) {
            Some(false) => {
                self.dispatch_invalid(node);
                false
            }
            _ => true,
        }
    }

    /// `reportValidity`: like [`Dom::check_validity`] but a form reports only
    /// its first invalid control.
    pub fn report_validity(&mut self, node: NodeId) -> bool {
        if self.tag(node) == Some("form") {
            if let Some(control) = self.validate_form(node).into_iter().next() {
                self.dispatch_invalid(control);
                return false;
            }
            return true;
        }
        self.check_validity(node)
    }

    /// Submit a form: validate, dispatch a cancelable `submit`, then return
    /// the submission data unless a listener prevented the default.
    pub fn submit_form(&mut self, form: NodeId) -> Option<FormSubmission> {
        self.submit_form_with(form, None)
    }

    /// Submit a form with an optional submitter control: the submitter's
    /// name/value pair joins the data and its `formaction`/`formmethod`/
    /// `formenctype`/`formtarget` attributes override the form's.
    pub fn submit_form_with(&mut self, form: NodeId, submitter: Option<NodeId>) -> Option<FormSubmission> {
        self.submit_form_point(form, submitter, None)
    }

    /// Submit a form with a submitter and an image click point; an
    /// `<input type="image">` submitter contributes `name.x`/`name.y` entries.
    pub fn submit_form_at(
        &mut self,
        form: NodeId,
        submitter: NodeId,
        client_x: i32,
        client_y: i32,
    ) -> Option<FormSubmission> {
        self.submit_form_point(form, Some(submitter), Some((client_x, client_y)))
    }

    fn submit_form_point(
        &mut self,
        form: NodeId,
        submitter: Option<NodeId>,
        image_point: Option<(i32, i32)>,
    ) -> Option<FormSubmission> {
        if self.tag(form) != Some("form") {
            return None;
        }
        let novalidate = self.has_attr(form, "novalidate")
            || submitter.map_or(false, |button| self.has_attr(button, "formnovalidate"));
        if !novalidate && !self.validate_form(form).is_empty() {
            return None;
        }
        let mut event = Event::new("submit").with_bubbles(true).with_cancelable(true);
        if let Some(button) = submitter {
            event = event.with_submitter(button);
        }
        let event = self.dispatch_event(form, event);
        if event.default_prevented {
            return None;
        }
        Some(self.build_submission(form, submitter, image_point))
    }

    fn build_submission(
        &self,
        form: NodeId,
        submitter: Option<NodeId>,
        image_point: Option<(i32, i32)>,
    ) -> FormSubmission {
        let action = submitter
            .and_then(|button| self.attr(button, "formaction"))
            .or_else(|| self.attr(form, "action"))
            .unwrap_or("")
            .to_string();
        let method = submitter
            .and_then(|button| self.attr(button, "formmethod"))
            .or_else(|| self.attr(form, "method"))
            .unwrap_or("get")
            .to_ascii_lowercase();
        let enctype = submitter
            .and_then(|button| self.attr(button, "formenctype"))
            .or_else(|| self.attr(form, "enctype"))
            .map(|value| value.trim().to_ascii_lowercase())
            .filter(|value| {
                matches!(
                    value.as_str(),
                    "application/x-www-form-urlencoded" | "multipart/form-data" | "text/plain"
                )
            })
            .unwrap_or_else(|| DEFAULT_ENCTYPE.to_string());
        let target = submitter
            .and_then(|button| self.attr(button, "formtarget"))
            .or_else(|| self.attr(form, "target"))
            .unwrap_or("")
            .to_string();
        let data = self.form_data_with_point(form, submitter, image_point);
        FormSubmission {
            action,
            method,
            enctype,
            target,
            data,
        }
    }

    /// The entries a submit button contributes to its form's data; an image
    /// submitter contributes `name.x`/`name.y` (0 when no click point was given).
    fn submitter_entries(
        &self,
        node: NodeId,
        image_point: Option<(i32, i32)>,
    ) -> Vec<(String, String)> {
        let Some(tag) = self.tag(node) else {
            return Vec::new();
        };
        let kind = self.input_type(node);
        let is_image = tag == "input" && kind == "image";
        let is_submit = match tag {
            "button" => {
                let kind = self
                    .attr(node, "type")
                    .unwrap_or("submit")
                    .to_ascii_lowercase();
                kind.is_empty() || kind == "submit"
            }
            "input" => kind == "submit" || kind == "image",
            _ => false,
        };
        if !is_submit {
            return Vec::new();
        }
        let Some(name) = self.attr(node, "name") else {
            return Vec::new();
        };
        if name.is_empty() {
            return Vec::new();
        }
        if is_image {
            let (x, y) = image_point.unwrap_or((0, 0));
            return vec![
                (format!("{}.x", name), x.to_string()),
                (format!("{}.y", name), y.to_string()),
            ];
        }
        let value = if tag == "button" {
            self.attr(node, "value")
                .map(|value| value.to_string())
                .unwrap_or_else(|| self.text_content(node))
        } else {
            self.attr(node, "value").unwrap_or("").to_string()
        };
        vec![(name.to_string(), value)]
    }

    /// The form's default submit button: the first submit button (or image)
    /// in tree order.
    pub fn default_submit_button(&self, form: NodeId) -> Option<NodeId> {
        if self.tag(form) != Some("form") {
            return None;
        }
        self.form_elements(form).into_iter().find(|&control| match self.tag(control) {
            Some("button") => {
                let kind = self
                    .attr(control, "type")
                    .unwrap_or("submit")
                    .to_ascii_lowercase();
                kind.is_empty() || kind == "submit"
            }
            Some("input") => matches!(self.input_type(control).as_str(), "submit" | "image"),
            _ => false,
        })
    }

    /// Implicit form submission from Enter on a single-line input: click the
    /// default submit button when there is one, otherwise submit the form when
    /// at most one text input blocks implicit submission.
    pub fn implicit_submit(&mut self, node: NodeId) -> bool {
        let Some(form) = self.form_owner(node) else {
            return false;
        };
        if let Some(button) = self.default_submit_button(form) {
            let event = self.click(button);
            return !event.default_prevented;
        }
        let blocking = self
            .form_elements(form)
            .into_iter()
            .filter(|&control| {
                self.tag(control) == Some("input")
                    && matches!(
                        self.input_type(control).as_str(),
                        "text" | "search" | "url" | "tel" | "email" | "password" | "number"
                    )
            })
            .count();
        blocking <= 1 && self.submit_form(form).is_some()
    }

    /// Reset a form's controls: dispatch a cancelable `reset`, then drop the
    /// edited state (value, checked/file state, selection, IME preedit and
    /// custom validity) of every form-owned control — including controls
    /// associated by `form="..."` outside the form — back to markup defaults.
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
        let controls = self.form_elements(form);
        let mut changed = false;
        for control in controls {
            if self.form_state.remove(&control).is_some() {
                changed = true;
            }
        }
        if changed {
            self.invalidate_all();
        }
        true
    }

    /// Dispatch `click` on `node` and apply the default action when not
    /// prevented: toggle a checkbox/radio, activate a label, submit or reset
    /// its form.
    pub fn click(&mut self, node: NodeId) -> Event {
        self.click_event(node, Event::new("click"))
    }

    /// Dispatch `click` at viewport coordinates `(client_x, client_y)` with
    /// `button`, then apply the same default action as [`Dom::click`].
    pub fn click_at(
        &mut self,
        node: NodeId,
        client_x: i32,
        client_y: i32,
        button: i16,
    ) -> Event {
        let buttons = if button >= 0 {
            1u16 << button.min(15)
        } else {
            0
        };
        let click = self.click_event(
            node,
            Event::new("click")
                .with_client(client_x, client_y)
                .with_button(button)
                .with_buttons(buttons),
        );
        if button == 2 {
            self.dispatch_event(
                node,
                Event::new("contextmenu")
                    .with_bubbles(true)
                    .with_cancelable(true)
                    .with_client(client_x, client_y)
                    .with_button(button)
                    .with_buttons(buttons),
            );
        } else if button == 1 {
            self.dispatch_event(
                node,
                Event::new("auxclick")
                    .with_bubbles(true)
                    .with_cancelable(true)
                    .with_client(client_x, client_y)
                    .with_button(button)
                    .with_buttons(buttons),
            );
        }
        click
    }

    fn click_event(&mut self, node: NodeId, event: Event) -> Event {
        let event = self.dispatch_event(node, event);
        if event.default_prevented || self.is_disabled(node) {
            return event;
        }
        let tag = self.tag(node).unwrap_or("");
        match tag {
            "label" => {
                if let Some(control) = self.label_control(node) {
                    if !self.is_disabled(control) {
                        let forwarded = Event::new("click")
                            .with_client(event.client_x, event.client_y)
                            .with_button(event.button)
                            .with_buttons(event.buttons);
                        self.click_event(control, forwarded);
                    }
                }
            }
            "input" => {
                let kind = self.input_type(node);
                match kind.as_str() {
                    "checkbox" => {
                        let next = !self.checked(node);
                        if self.set_checked(node, next) {
                            let detail = if next { "true" } else { "false" };
                            self.dispatch_value_event(node, "input", detail);
                            self.dispatch_value_event(node, "change", detail);
                        }
                    }
                    "radio" => {
                        if self.set_checked(node, true) {
                            self.dispatch_value_event(node, "input", "true");
                            self.dispatch_value_event(node, "change", "true");
                        }
                    }
                    "submit" => {
                        if let Some(form) = self.form_owner(node) {
                            self.submit_form_with(form, Some(node));
                        }
                    }
                    "image" => {
                        if let Some(form) = self.form_owner(node) {
                            self.submit_form_at(form, node, event.client_x, event.client_y);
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
                        self.submit_form_with(form, Some(node));
                    }
                }
            }
            _ => {}
        }
        event
    }

    fn label_control(&self, label: NodeId) -> Option<NodeId> {
        if let Some(for_id) = self.attr(label, "for") {
            let target = self.get_element_by_id(for_id)?;
            return if self.is_form_control(target) {
                Some(target)
            } else {
                None
            };
        }
        self.descendants(label)
            .into_iter()
            .find(|&node| self.is_form_control(node))
    }

    /// True for controls, links with `href`, and elements with `tabindex`.
    pub fn is_focusable(&self, node: NodeId) -> bool {
        if self.is_disabled(node) {
            return false;
        }
        if self.tag(node) == Some("input") && self.input_type(node) == "hidden" {
            return false;
        }
        if self.has_attr(node, "tabindex") {
            return true;
        }
        if self.contenteditable_host(node) == Some(node) {
            return true;
        }
        match self.tag(node) {
            Some("input") | Some("textarea") | Some("select") | Some("button") => true,
            Some("a") => self.has_attr(node, "href"),
            _ => false,
        }
    }

    fn tab_index(&self, node: NodeId) -> i32 {
        self.attr(node, "tabindex")
            .and_then(|value| value.trim().parse::<i32>().ok())
            .unwrap_or(0)
    }

    /// Sequential focus order: positive `tabindex` ascending (ties in document
    /// order), then natural order (`tabindex=0` or unset). Negative `tabindex`
    /// elements stay programmatically focusable but out of the tab sequence.
    pub fn tab_order(&self) -> Vec<NodeId> {
        let mut positive: Vec<(i32, usize, NodeId)> = Vec::new();
        let mut natural: Vec<NodeId> = Vec::new();
        for (order, node) in self.elements_by_tag_name("*").into_iter().enumerate() {
            if !self.is_focusable(node) {
                continue;
            }
            let index = self.tab_index(node);
            if index > 0 {
                positive.push((index, order, node));
            } else if index == 0 {
                natural.push(node);
            }
        }
        positive.sort_by_key(|(index, order, _)| (*index, *order));
        positive
            .into_iter()
            .map(|(_, _, node)| node)
            .chain(natural)
            .collect()
    }

    /// Move focus to the next tab-order element (wrapping around).
    pub fn focus_next(&mut self) -> Option<NodeId> {
        let order = self.tab_order();
        if order.is_empty() {
            return None;
        }
        let next = match self
            .active_element
            .and_then(|active| order.iter().position(|&node| node == active))
        {
            Some(position) => order[(position + 1) % order.len()],
            None => order[0],
        };
        self.focus(next);
        Some(next)
    }

    /// Move focus to the previous tab-order element (wrapping around).
    pub fn focus_previous(&mut self) -> Option<NodeId> {
        let order = self.tab_order();
        if order.is_empty() {
            return None;
        }
        let previous = match self
            .active_element
            .and_then(|active| order.iter().position(|&node| node == active))
        {
            Some(0) => order[order.len() - 1],
            Some(position) => order[position - 1],
            None => order[order.len() - 1],
        };
        self.focus(previous);
        Some(previous)
    }

    pub fn active_element(&self) -> Option<NodeId> {
        self.active_element
    }

    /// Focus a focusable element: blur the previous active element, then
    /// dispatch a non-bubbling `focus` and a bubbling `focusin` carrying the
    /// previous element as `related_target`.
    pub fn focus(&mut self, node: NodeId) -> bool {
        if node >= self.len() || !self.is_focusable(node) {
            return false;
        }
        if self.active_element == Some(node) {
            return true;
        }
        let previous = self.active_element;
        if previous.is_some() {
            self.blur_toward(Some(node));
        }
        self.active_element = Some(node);
        let mut focus = Event::new("focus")
            .with_bubbles(false)
            .with_cancelable(false);
        let mut focusin = Event::new("focusin")
            .with_bubbles(true)
            .with_cancelable(false);
        if let Some(previous) = previous {
            focus = focus.with_related_target(previous);
            focusin = focusin.with_related_target(previous);
        }
        self.dispatch_event(node, focus);
        self.dispatch_event(node, focusin);
        true
    }

    /// Clear the active element, dispatching a non-bubbling `blur` then a
    /// bubbling `focusout`.
    pub fn blur(&mut self) -> bool {
        self.blur_toward(None)
    }

    fn blur_toward(&mut self, next: Option<NodeId>) -> bool {
        let Some(previous) = self.active_element.take() else {
            return false;
        };
        // End any live IME composition before blur: commit the preedit text
        // (as browsers do on focus loss) so the control does not stay in
        // composing state forever, suppressing later keys and eating text
        // typed after refocus through the composition-commit path.
        if let Some(preedit) = self.composition_text(previous) {
            let committed =
                !preedit.is_empty() && self.composition_commit(previous, &preedit.clone());
            if !committed {
                self.composition_cancel(previous);
            }
        }
        self.commit_value(previous);
        let mut blur = Event::new("blur")
            .with_bubbles(false)
            .with_cancelable(false);
        let mut focusout = Event::new("focusout")
            .with_bubbles(true)
            .with_cancelable(false);
        if let Some(next) = next {
            blur = blur.with_related_target(next);
            focusout = focusout.with_related_target(next);
        }
        self.dispatch_event(previous, blur);
        self.dispatch_event(previous, focusout);
        true
    }
}

#[derive(Clone, Debug)]
enum PatternAtomKind {
    Literal(char),
    Any,
    Digit,
    Word,
    Space,
    Class {
        negated: bool,
        items: Vec<PatternClassItem>,
    },
}

#[derive(Clone, Debug)]
enum PatternClassItem {
    Char(char),
    Range(char, char),
    Digit,
    Word,
    Space,
}

#[derive(Clone, Copy, Debug)]
enum PatternQuantifier {
    One,
    ZeroOrOne,
    ZeroOrMore,
    OneOrMore,
}

struct PatternAtom {
    kind: PatternAtomKind,
    quantifier: PatternQuantifier,
}

impl Dom {
    /// Resolve an element-index path from `layout_element_boxes` to its node.
    pub fn element_at_path(&self, path: &[usize]) -> Option<NodeId> {
        if path.is_empty() {
            return None;
        }
        let mut current = DOCUMENT;
        for &index in path {
            let elements = self.element_children(current);
            current = *elements.get(index)?;
        }
        Some(current)
    }

    /// The innermost laid-out element containing viewport point `(x, y)`.
    pub fn element_at_point(&self, boxes: &[ElementBox], x: i32, y: i32) -> Option<NodeId> {
        let mut best: Option<(usize, NodeId)> = None;
        for b in boxes {
            if !b.pointer_events {
                continue;
            }
            if b.width <= 0 || b.height <= 0 {
                continue;
            }
            if x < b.x || y < b.y || x >= b.x + b.width || y >= b.y + b.height {
                continue;
            }
            let Some(node) = self.element_at_path(&b.path) else {
                continue;
            };
            if best.map_or(true, |(depth, _)| b.path.len() >= depth) {
                best = Some((b.path.len(), node));
            }
        }
        best.map(|(_, node)| node)
    }

    fn box_for_node<'a>(&self, boxes: &'a [ElementBox], node: NodeId) -> Option<&'a ElementBox> {
        boxes
            .iter()
            .rev()
            .find(|b| self.element_at_path(&b.path) == Some(node))
    }

    fn caret_index_for_x(&self, node: NodeId, box_rect: &ElementBox, x: i32) -> usize {
        let len = self
            .value(node)
            .unwrap_or_else(|| self.text_content(node))
            .chars()
            .count();
        if box_rect.width <= 0 {
            return len;
        }
        let rel = (x - box_rect.x).clamp(0, box_rect.width);
        ((rel as i64 * len as i64) / box_rect.width as i64) as usize
    }

    /// Use the queued input time for click/dblclick timing when the host
    /// worker supplies it. The worker stamps each queued input at enqueue;
    /// a slow pump turn between the two clicks of a double-click must not
    /// widen an 80 ms double-click past the 500 ms window.
    pub fn set_input_time(&mut self, at: Option<std::time::Instant>) {
        self.input_time = at;
    }

    /// Route one host window input event into the page DOM: pointer presses
    /// focus and click the hit element; keys dispatch to the active element;
    /// text and IME preedit/commit edit the focused control.
    pub fn handle_input(&mut self, boxes: &[ElementBox], event: &jawn_ui::InputEvent) -> bool {
        use jawn_ui::{InputEvent, Key, PointerButton};
        match event {
            InputEvent::PointerButton {
                x,
                y,
                button,
                pressed: true,
            } => {
                let Some(hit) = self.element_at_point(boxes, *x, *y) else {
                    return false;
                };
                let mut focus = Some(hit);
                while let Some(node) = focus {
                    if self.is_focusable(node) {
                        self.focus(node);
                        break;
                    }
                    focus = self.parent(node);
                }
                let code = match button {
                    PointerButton::Left => 0,
                    PointerButton::Middle => 1,
                    PointerButton::Right => 2,
                    PointerButton::Other(n) => (*n).min(i16::MAX as u32) as i16,
                };
                // Click is a press+release pair (job 00000660): remember the
                // press target; the release arm fires click (and dblclick)
                // only if it lands on the same node.
                self.press_target = Some((hit, code));
                if code == 0 && self.is_text_editable(hit) {
                    if let Some(rect) = self.box_for_node(boxes, hit) {
                        let index = self.caret_index_for_x(hit, rect, *x);
                        self.set_selection(hit, index, index);
                        self.drag_anchor = Some((hit, index));
                    }
                }
                true
            }
            InputEvent::PointerButton {
                x,
                y,
                button,
                pressed: false,
            } => {
                let had_drag = self.drag_anchor.take().is_some();
                let code = match button {
                    PointerButton::Left => 0,
                    PointerButton::Middle => 1,
                    PointerButton::Right => 2,
                    PointerButton::Other(n) => (*n).min(i16::MAX as u32) as i16,
                };
                let mut clicked = false;
                if let Some((press_node, press_code)) = self.press_target.take() {
                    if press_code == code
                        && self.element_at_point(boxes, *x, *y) == Some(press_node)
                    {
                        self.click_at(press_node, *x, *y, code);
                        clicked = true;
                        let now = self
                            .input_time
                            .unwrap_or_else(std::time::Instant::now);
                        if let Some((last_node, last_at)) = self.last_click {
                            if last_node == press_node
                                && now.duration_since(last_at)
                                    < std::time::Duration::from_millis(500)
                            {
                                self.double_click(press_node, *x, *y, code);
                            }
                        }
                        self.last_click = Some((press_node, now));
                    }
                }
                had_drag || clicked
            }
            InputEvent::PointerMove { x, .. } => {
                let Some((node, anchor)) = self.drag_anchor else {
                    return false;
                };
                let Some(rect) = self.box_for_node(boxes, node) else {
                    return false;
                };
                let index = self.caret_index_for_x(node, rect, *x);
                let (start, end) = if index < anchor {
                    (index, anchor)
                } else {
                    (anchor, index)
                };
                self.set_selection(node, start, end);
                true
            }
            InputEvent::Focus { focused: false } => self.blur(),
            InputEvent::Key {
                key,
                pressed: true,
                modifiers,
            } => {
                let Some(node) = self.active_element() else {
                    return false;
                };
                let name = match key {
                    Key::Space => " ".to_string(),
                    Key::Left => "ArrowLeft".to_string(),
                    Key::Right => "ArrowRight".to_string(),
                    Key::Up => "ArrowUp".to_string(),
                    Key::Down => "ArrowDown".to_string(),
                    other => other.name(),
                };
                let modifiers = Modifiers {
                    shift: modifiers.shift,
                    ctrl: modifiers.ctrl,
                    alt: modifiers.alt,
                    meta: modifiers.logo,
                };
                self.key_down(node, &name, modifiers);
                true
            }
            InputEvent::Text { text } => {
                let Some(node) = self.active_element() else {
                    return false;
                };
                if !self.is_text_editable(node) {
                    return false;
                }
                if self.composition_text(node).is_some() {
                    self.composition_commit(node, text);
                } else {
                    self.insert_text(node, text);
                }
                true
            }
            InputEvent::Preedit { text } => {
                let Some(node) = self.active_element() else {
                    return false;
                };
                if !self.is_text_editable(node) {
                    return false;
                }
                if text.is_empty() {
                    if self.composition_text(node).is_some() {
                        self.composition_cancel(node);
                    }
                    return true;
                }
                if self.composition_text(node).is_none() {
                    self.composition_start(node);
                }
                self.composition_update(node, text);
                true
            }
            InputEvent::PointerAxis { x, y, dx, dy, .. } => {
                if *dx == 0 && *dy == 0 {
                    return false;
                }
                // The Wayland host decodes wl_pointer axis into PointerAxis;
                // dispatch a bubbling wheel so page scroll/timeline/taskbar
                // handlers fire. This previously fell through to `_ => false`.
                let Some(hit) = self.element_at_point(boxes, *x, *y) else {
                    return false;
                };
                self.wheel(hit, *dx, *dy, *x, *y);
                true
            }
            _ => false,
        }
    }
}

impl PatternAtomKind {
    fn matches(&self, ch: char) -> bool {
        match self {
            PatternAtomKind::Literal(expected) => ch == *expected,
            PatternAtomKind::Any => ch != '\n',
            PatternAtomKind::Digit => ch.is_ascii_digit(),
            PatternAtomKind::Word => ch.is_ascii_alphanumeric() || ch == '_',
            PatternAtomKind::Space => ch.is_whitespace(),
            PatternAtomKind::Class { negated, items } => {
                let hit = items.iter().any(|item| item.matches(ch));
                if *negated {
                    !hit
                } else {
                    hit
                }
            }
        }
    }
}

impl PatternClassItem {
    fn matches(&self, ch: char) -> bool {
        match self {
            PatternClassItem::Char(expected) => ch == *expected,
            PatternClassItem::Range(start, end) => ch >= *start && ch <= *end,
            PatternClassItem::Digit => ch.is_ascii_digit(),
            PatternClassItem::Word => ch.is_ascii_alphanumeric() || ch == '_',
            PatternClassItem::Space => ch.is_whitespace(),
        }
    }
}

/// Match an HTML `pattern` attribute value: an anchored regex subset with
/// literals, `.`, classes (`[a-z]`, `[^…]`, `\d`/`\w`/`\s`) and `* + ?`.
fn matches_pattern(pattern: &str, value: &str) -> bool {
    let mut pattern = pattern.trim();
    if let Some(rest) = pattern.strip_prefix('^') {
        pattern = rest;
    }
    if let Some(rest) = pattern.strip_suffix('$') {
        pattern = rest;
    }
    let chars: Vec<char> = pattern.chars().collect();
    let mut atoms = Vec::new();
    let mut index = 0usize;
    while index < chars.len() {
        let Some((kind, next)) = parse_pattern_atom(&chars, index) else {
            return false;
        };
        index = next;
        let quantifier = match chars.get(index) {
            Some('*') => {
                index += 1;
                PatternQuantifier::ZeroOrMore
            }
            Some('+') => {
                index += 1;
                PatternQuantifier::OneOrMore
            }
            Some('?') => {
                index += 1;
                PatternQuantifier::ZeroOrOne
            }
            _ => PatternQuantifier::One,
        };
        atoms.push(PatternAtom { kind, quantifier });
    }
    let value_chars: Vec<char> = value.chars().collect();
    match_pattern_atoms(&atoms, &value_chars)
}

fn parse_pattern_atom(chars: &[char], index: usize) -> Option<(PatternAtomKind, usize)> {
    let ch = *chars.get(index)?;
    match ch {
        '.' => Some((PatternAtomKind::Any, index + 1)),
        '\\' => {
            let escaped = *chars.get(index + 1)?;
            let kind = match escaped {
                'd' => PatternAtomKind::Digit,
                'w' => PatternAtomKind::Word,
                's' => PatternAtomKind::Space,
                other => PatternAtomKind::Literal(other),
            };
            Some((kind, index + 2))
        }
        '[' => {
            let mut cursor = index + 1;
            let negated = chars.get(cursor) == Some(&'^');
            if negated {
                cursor += 1;
            }
            let mut items = Vec::new();
            let mut first = true;
            while cursor < chars.len() {
                if chars[cursor] == ']' && !first {
                    return Some((PatternAtomKind::Class { negated, items }, cursor + 1));
                }
                first = false;
                let (item, next) = parse_class_item(chars, cursor)?;
                cursor = next;
                if let PatternClassItem::Char(start) = item {
                    if chars.get(cursor) == Some(&'-')
                        && chars
                            .get(cursor + 1)
                            .map_or(false, |&end| end != ']')
                    {
                        let end = *chars.get(cursor + 1)?;
                        if start <= end {
                            items.push(PatternClassItem::Range(start, end));
                            cursor += 2;
                            continue;
                        }
                    }
                    items.push(PatternClassItem::Char(start));
                } else {
                    items.push(item);
                }
            }
            None
        }
        _ => Some((PatternAtomKind::Literal(ch), index + 1)),
    }
}

fn parse_class_item(chars: &[char], index: usize) -> Option<(PatternClassItem, usize)> {
    let ch = *chars.get(index)?;
    if ch == '\\' {
        let escaped = *chars.get(index + 1)?;
        let item = match escaped {
            'd' => PatternClassItem::Digit,
            'w' => PatternClassItem::Word,
            's' => PatternClassItem::Space,
            other => PatternClassItem::Char(other),
        };
        Some((item, index + 2))
    } else {
        Some((PatternClassItem::Char(ch), index + 1))
    }
}

fn match_pattern_atoms(atoms: &[PatternAtom], text: &[char]) -> bool {
    let Some((atom, rest)) = atoms.split_first() else {
        return text.is_empty();
    };
    match atom.quantifier {
        PatternQuantifier::One => {
            !text.is_empty()
                && atom.kind.matches(text[0])
                && match_pattern_atoms(rest, &text[1..])
        }
        PatternQuantifier::ZeroOrOne => {
            if !text.is_empty()
                && atom.kind.matches(text[0])
                && match_pattern_atoms(rest, &text[1..])
            {
                return true;
            }
            match_pattern_atoms(rest, text)
        }
        PatternQuantifier::ZeroOrMore | PatternQuantifier::OneOrMore => {
            let minimum = usize::from(matches!(atom.quantifier, PatternQuantifier::OneOrMore));
            let mut ends = Vec::new();
            if minimum == 0 {
                ends.push(0);
            }
            let mut position = 0usize;
            while position < text.len() && atom.kind.matches(text[position]) {
                position += 1;
                ends.push(position);
            }
            for &end in ends.iter().rev() {
                if match_pattern_atoms(rest, &text[end..]) {
                    return true;
                }
            }
            false
        }
    }
}

/// Shared constraint validation flags for a live control or a parsed-tree
/// snapshot.
pub fn control_validity_flags(
    tag: &str,
    kind: &str,
    value: &str,
    checked: bool,
    attr: impl Fn(&str) -> Option<String>,
) -> ValidityState {
    let mut state = ValidityState::default();
    if tag == "button" {
        return state;
    }
    if attr("required").is_some() {
        let empty = if tag == "input" && (kind == "checkbox" || kind == "radio") {
            !checked
        } else {
            value.trim().is_empty()
        };
        if empty {
            state.value_missing = true;
        }
    }
    if tag == "input" && kind == "email" && !value.trim().is_empty() {
        let valid = if attr("multiple").is_some() {
            value.split(',').all(|part| {
                let part = part.trim();
                part.is_empty() || valid_email(part)
            })
        } else {
            valid_email(value.trim())
        };
        if !valid {
            state.type_mismatch = true;
        }
    }
    if tag == "input" && kind == "url" && !value.trim().is_empty() && !valid_url(value.trim()) {
        state.type_mismatch = true;
    }
    if tag == "input"
        && matches!(
            kind,
            "text" | "search" | "url" | "tel" | "email" | "password"
        )
    {
        if let Some(pattern) = attr("pattern") {
            if !pattern.is_empty() && !matches_pattern(&pattern, value) {
                state.pattern_mismatch = true;
            }
        }
    }
    if tag == "input" || tag == "textarea" {
        if !value.is_empty() {
            let length = value.chars().count() as i64;
            if let Some(min) = attr("minlength").and_then(|text| text.trim().parse::<i64>().ok()) {
                if length < min {
                    state.too_short = true;
                }
            }
            if let Some(max) = attr("maxlength").and_then(|text| text.trim().parse::<i64>().ok()) {
                if length > max {
                    state.too_long = true;
                }
            }
        }
    }
    if tag == "input" && matches!(kind, "number" | "range") && !value.trim().is_empty() {
        match value.trim().parse::<f64>() {
            Ok(number) => {
                let min = attr("min").and_then(|text| text.trim().parse::<f64>().ok());
                let max = attr("max").and_then(|text| text.trim().parse::<f64>().ok());
                if let Some(min) = min {
                    if number < min {
                        state.range_underflow = true;
                    }
                }
                if let Some(max) = max {
                    if number > max {
                        state.range_overflow = true;
                    }
                }
                if !state.range_underflow && !state.range_overflow {
                    let step = attr("step");
                    let step = step.as_deref().map(str::trim);
                    if step != Some("any") {
                        let step_value = step
                            .and_then(|text| text.parse::<f64>().ok())
                            .unwrap_or(1.0);
                        if step_value > 0.0 {
                            let base = min.unwrap_or(0.0);
                            let ratio = (number - base) / step_value;
                            if (ratio - ratio.round()).abs() > 1e-9 {
                                state.step_mismatch = true;
                            }
                        }
                    }
                }
            }
            Err(_) => state.bad_input = true,
        }
    }
    state
}

/// Whether a control has a range (`min`/`max`) and its value sits within it:
/// `Some(true)` in range, `Some(false)` out of range, `None` when no range
/// applies (not a number/range input, no bound, empty or unparseable value).
pub fn control_range_status(
    tag: &str,
    kind: &str,
    value: &str,
    checked: bool,
    attr: impl Fn(&str) -> Option<String>,
) -> Option<bool> {
    if tag != "input" || !matches!(kind, "number" | "range") {
        return None;
    }
    if value.trim().is_empty() || (attr("min").is_none() && attr("max").is_none()) {
        return None;
    }
    let state = control_validity_flags(tag, kind, value, checked, attr);
    if state.range_underflow || state.range_overflow || state.bad_input {
        Some(false)
    } else {
        Some(true)
    }
}

/// Shared constraint validation for a live control or a parsed-tree snapshot.
pub fn control_value_valid(
    tag: &str,
    kind: &str,
    value: &str,
    checked: bool,
    attr: impl Fn(&str) -> Option<String>,
) -> bool {
    control_validity_flags(tag, kind, value, checked, attr).valid()
}

fn valid_email(value: &str) -> bool {
    let Some((local, domain)) = value.split_once('@') else {
        return false;
    };
    !local.is_empty()
        && !domain.is_empty()
        && !domain.contains('@')
        && !value.chars().any(char::is_whitespace)
}

fn valid_url(value: &str) -> bool {
    let Some((scheme, rest)) = value.split_once(':') else {
        return false;
    };
    if scheme.is_empty()
        || !scheme
            .chars()
            .next()
            .map_or(false, |ch| ch.is_ascii_alphabetic())
        || !scheme
            .chars()
            .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '+' | '-' | '.'))
    {
        return false;
    }
    if matches!(scheme.to_ascii_lowercase().as_str(), "http" | "https") {
        let rest = rest.strip_prefix("//").unwrap_or("");
        let host = rest.split(['/', '?', '#']).next().unwrap_or("");
        !host.is_empty()
    } else {
        !rest.is_empty()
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
                enctype: "application/x-www-form-urlencoded".to_string(),
                target: String::new(),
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

    #[test]
    fn focus_and_blur_track_the_active_element() {
        let mut dom = Dom::parse(
            "<form><input id=\"a\" name=\"a\"><input id=\"c\" name=\"c\"><button id=\"b\" disabled>B</button><div id=\"plain\"></div></form>",
        );
        let a = dom.get_element_by_id("a").unwrap();
        let c = dom.get_element_by_id("c").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let plain = dom.get_element_by_id("plain").unwrap();
        assert!(dom.focus(a));
        assert_eq!(dom.active_element(), Some(a));

        let seen = Rc::new(RefCell::new(Vec::<String>::new()));
        let blur_seen = seen.clone();
        dom.add_event_listener(a, "blur", false, move |_, _| {
            blur_seen.borrow_mut().push("blur".into());
        });
        let focus_seen = seen.clone();
        dom.add_event_listener(c, "focus", false, move |_, _| {
            focus_seen.borrow_mut().push("focus".into());
        });

        assert!(!dom.focus(b), "a disabled button is not focusable");
        assert!(!dom.focus(plain), "a plain div needs tabindex");
        assert!(dom.focus(a), "already focused is a no-op success");
        assert!(dom.focus(c));
        assert_eq!(dom.active_element(), Some(c));
        assert_eq!(*seen.borrow(), vec!["blur", "focus"]);
        assert!(dom.blur());
        assert_eq!(dom.active_element(), None);
    }

    #[test]
    fn labels_and_disabled_fieldsets_drive_controls() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><label id=\"l1\" for=\"c1\">One</label><input id=\"c1\" type=\"checkbox\" name=\"c1\">\
             <label id=\"l2\"><input id=\"c2\" type=\"checkbox\" name=\"c2\">Two</label>\
             <fieldset disabled><input id=\"inside\" name=\"inside\" value=\"x\"></fieldset></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let l1 = dom.get_element_by_id("l1").unwrap();
        let l2 = dom.get_element_by_id("l2").unwrap();
        let c1 = dom.get_element_by_id("c1").unwrap();
        let c2 = dom.get_element_by_id("c2").unwrap();
        let inside = dom.get_element_by_id("inside").unwrap();
        dom.click(l1);
        assert!(dom.checked(c1));
        dom.click(l2);
        assert!(dom.checked(c2));
        assert!(dom.is_disabled(inside));
        assert!(!dom.is_focusable(inside));
        assert!(!dom
            .form_data(form)
            .iter()
            .any(|(name, _)| name == "inside"));
        assert!(dom.submit_form(form).is_some(), "disabled controls do not block");
    }

    #[test]
    fn submitter_overrides_and_novalidate_affect_submission() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/default\" method=\"get\"><input id=\"req\" name=\"req\" required>\
             <button id=\"go\" type=\"submit\" formaction=\"/override\" formmethod=\"post\" formnovalidate>Go</button>\
             <button id=\"plain\" type=\"submit\">Plain</button></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let plain = dom.get_element_by_id("plain").unwrap();
        assert!(dom.submit_form(form).is_none(), "required blocks the default");
        assert!(dom.submit_form_with(form, Some(plain)).is_none());
        let submission = dom.submit_form_with(form, Some(go)).unwrap();
        assert_eq!(submission.action, "/override");
        assert_eq!(submission.method, "post");
        assert_eq!(submission.data, vec![("req".to_string(), String::new())]);
        dom.set_attribute(form, "novalidate", "").unwrap();
        let submission = dom.submit_form(form).unwrap();
        assert_eq!(submission.action, "/default");
    }

    #[test]
    fn length_and_number_constraints_validate() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"code\" name=\"code\" minlength=\"3\" maxlength=\"5\"><input id=\"n\" name=\"n\" type=\"number\" min=\"1\" max=\"10\"></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let code = dom.get_element_by_id("code").unwrap();
        let n = dom.get_element_by_id("n").unwrap();
        dom.set_value(code, "ab");
        assert_eq!(dom.validate_form(form), vec![code]);
        dom.set_value(code, "abcd");
        assert!(dom.validate_form(form).is_empty());
        dom.set_value(n, "11");
        assert_eq!(dom.validate_form(form), vec![n]);
        dom.set_value(n, "10");
        assert!(dom.validate_form(form).is_empty());
        dom.set_value(n, "abc");
        assert_eq!(dom.validate_form(form), vec![n]);
    }

    #[test]
    fn multiple_select_and_pattern_validate_and_collect_values() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><select id=\"s\" name=\"s\" multiple><option value=\"a\">A</option><option value=\"b\" selected>B</option><option value=\"c\">C</option></select><input id=\"code\" name=\"code\" pattern=\"[a-z]+\" required></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let select = dom.get_element_by_id("s").unwrap();
        let code = dom.get_element_by_id("code").unwrap();
        assert!(dom.is_multiple_select(select));
        assert_eq!(dom.selected_values(select), vec!["b".to_string()]);
        assert_eq!(dom.value(select), Some("b".to_string()));
        let data = dom.form_data(form);
        assert!(data.contains(&("s".to_string(), "b".to_string())));

        dom.set_selected_values(select, &["a", "c"]);
        assert_eq!(
            dom.selected_values(select),
            vec!["a".to_string(), "c".to_string()]
        );
        let data = dom.form_data(form);
        assert!(data.contains(&("s".to_string(), "a".to_string())));
        assert!(data.contains(&("s".to_string(), "c".to_string())));
        assert!(!data.contains(&("s".to_string(), "b".to_string())));

        dom.set_value(code, "abc");
        assert!(dom.validate_form(form).is_empty());
        dom.set_value(code, "ABC");
        assert_eq!(dom.validate_form(form), vec![code]);
        assert!(matches_pattern("a+b?", "aab"));
        assert!(matches_pattern("^[a-z]+$", "abc"));
        assert!(!matches_pattern("[a-z][a-z][a-z]", "ab"));
        assert!(matches_pattern("\\d+", "123"));
        assert!(matches_pattern("[^0-9]+", "abc"));
        assert!(matches_pattern("\\w+@\\w+\\.\\w+", "a@b.c"));
    }

    #[test]
    fn control_and_form_validity_state() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"req\" name=\"req\" required><input id=\"ro\" name=\"ro\" required readonly><input id=\"dis\" name=\"dis\" required disabled><button id=\"btn\" type=\"button\">B</button><input id=\"hid\" type=\"hidden\" required></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let req = dom.get_element_by_id("req").unwrap();
        let readonly = dom.get_element_by_id("ro").unwrap();
        let disabled = dom.get_element_by_id("dis").unwrap();
        let button = dom.get_element_by_id("btn").unwrap();
        let hidden = dom.get_element_by_id("hid").unwrap();
        assert_eq!(dom.control_validity(req), Some(false));
        assert_eq!(dom.control_validity(readonly), None);
        assert_eq!(dom.control_validity(disabled), None);
        assert_eq!(dom.control_validity(button), None);
        assert_eq!(dom.control_validity(hidden), None);
        assert_eq!(dom.form_validity(form), Some(false));
        assert_eq!(dom.validate_form(form), vec![req]);
        dom.set_value(req, "ok");
        assert_eq!(dom.control_validity(req), Some(true));
        assert_eq!(dom.form_validity(form), Some(true));
        assert_eq!(dom.form_validity(req), None);
    }

    #[test]
    fn tab_order_follows_tabindex_and_moves_focus() {
        let mut dom = Dom::parse(
            "<form><input id=\"a\" name=\"a\"><button id=\"b\">B</button><a id=\"link\" href=\"/x\">L</a><div id=\"neg\" tabindex=\"-1\"></div><span id=\"zero\" tabindex=\"0\"></span><input id=\"last\" tabindex=\"2\"><input id=\"first\" tabindex=\"1\"><input id=\"disabled\" disabled><input id=\"hidden\" type=\"hidden\"></form>",
        );
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let link = dom.get_element_by_id("link").unwrap();
        let neg = dom.get_element_by_id("neg").unwrap();
        let zero = dom.get_element_by_id("zero").unwrap();
        let last = dom.get_element_by_id("last").unwrap();
        let first = dom.get_element_by_id("first").unwrap();
        let disabled = dom.get_element_by_id("disabled").unwrap();
        let hidden = dom.get_element_by_id("hidden").unwrap();
        assert_eq!(dom.tab_order(), vec![first, last, a, b, link, zero]);
        assert!(!dom.is_focusable(disabled));
        assert!(!dom.is_focusable(hidden));
        assert!(dom.is_focusable(neg));
        assert_eq!(dom.focus_next(), Some(first));
        assert_eq!(dom.active_element(), Some(first));
        assert_eq!(dom.focus_next(), Some(last));
        assert_eq!(dom.focus_next(), Some(a));
        assert_eq!(dom.focus_next(), Some(b));
        assert_eq!(dom.focus_next(), Some(link));
        assert_eq!(dom.focus_next(), Some(zero));
        assert_eq!(dom.focus_next(), Some(first), "wraps to the start");
        assert_eq!(dom.focus_previous(), Some(zero), "wraps to the end");
        assert_eq!(dom.focus_previous(), Some(link));
        assert!(dom.focus(neg));
        assert_eq!(
            dom.focus_next(),
            Some(first),
            "off-sequence active restarts at the first"
        );
    }

    #[test]
    fn user_edits_dispatch_input_commit_and_blur_change() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"t\" name=\"t\" value=\"old\"><textarea id=\"a\" name=\"a\">old</textarea><select id=\"s\" name=\"s\"><option value=\"x\">X</option><option value=\"y\">Y</option></select></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let input = dom.get_element_by_id("t").unwrap();
        let textarea = dom.get_element_by_id("a").unwrap();
        let select = dom.get_element_by_id("s").unwrap();
        let events = Rc::new(RefCell::new(Vec::<String>::new()));
        let input_sink = events.clone();
        dom.add_event_listener(form, "input", false, move |event, _| {
            input_sink.borrow_mut().push(format!(
                "input:{}",
                event.detail.clone().unwrap_or_default()
            ));
        });
        let change_sink = events.clone();
        dom.add_event_listener(form, "change", false, move |event, _| {
            change_sink.borrow_mut().push(format!(
                "change:{}",
                event.detail.clone().unwrap_or_default()
            ));
        });

        dom.set_value(input, "prog");
        assert!(events.borrow().is_empty(), "programmatic set is silent");
        assert!(dom.edit_value(input, "new"));
        assert_eq!(*events.borrow(), vec!["input:new"]);
        assert!(dom.commit_value(input));
        assert_eq!(*events.borrow(), vec!["input:new", "change:new"]);
        assert!(!dom.commit_value(input), "nothing pending a second time");

        dom.focus(input);
        dom.edit_value(input, "typed");
        dom.blur();
        assert_eq!(
            events.borrow().last().map(String::as_str),
            Some("change:typed")
        );
        dom.focus(textarea);
        dom.edit_value(textarea, "line2");
        dom.blur();
        assert_eq!(
            events.borrow().last().map(String::as_str),
            Some("change:line2")
        );

        assert!(dom.edit_value(select, "y"));
        let seen = events.borrow().clone();
        assert!(seen.ends_with(&["input:y".to_string(), "change:y".to_string()]));
    }

    #[test]
    fn checkbox_click_and_file_inputs_dispatch_and_validate() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"c\" type=\"checkbox\" name=\"c\"><input id=\"file\" name=\"doc\" type=\"file\" required multiple><input id=\"single\" name=\"single\" type=\"file\"></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let checkbox = dom.get_element_by_id("c").unwrap();
        let file = dom.get_element_by_id("file").unwrap();
        let single = dom.get_element_by_id("single").unwrap();
        let events = Rc::new(RefCell::new(Vec::<String>::new()));
        let input_sink = events.clone();
        dom.add_event_listener(form, "input", false, move |event, _| {
            input_sink.borrow_mut().push(format!(
                "input:{}",
                event.detail.clone().unwrap_or_default()
            ));
        });
        let change_sink = events.clone();
        dom.add_event_listener(form, "change", false, move |event, _| {
            change_sink.borrow_mut().push(format!(
                "change:{}",
                event.detail.clone().unwrap_or_default()
            ));
        });

        dom.click(checkbox);
        assert_eq!(*events.borrow(), vec!["input:true", "change:true"]);
        events.borrow_mut().clear();

        assert!(!dom.set_value(file, "x"), "file value is host-provided");
        assert_eq!(dom.control_validity(file), Some(false));
        assert_eq!(dom.form_validity(form), Some(false));
        assert!(dom.set_files(file, &["a.txt", "b.txt"]));
        assert_eq!(*events.borrow(), vec!["input:a.txt, b.txt", "change:a.txt, b.txt"]);
        assert_eq!(dom.files(file), vec!["a.txt", "b.txt"]);
        assert_eq!(dom.value(file), Some("a.txt, b.txt".to_string()));
        assert_eq!(dom.control_validity(file), Some(true));
        assert_eq!(dom.form_validity(form), Some(true));
        let data = dom.form_data(form);
        assert!(data.contains(&("c".to_string(), "on".to_string())));
        assert!(data.contains(&("doc".to_string(), "a.txt".to_string())));
        assert!(data.contains(&("doc".to_string(), "b.txt".to_string())));
        assert!(!data.iter().any(|(name, _)| name == "single"));

        assert!(dom.set_files(single, &["one.pdf", "two.pdf"]));
        let data = dom.form_data(form);
        assert!(data.contains(&("single".to_string(), "one.pdf".to_string())));
        assert!(!data
            .iter()
            .any(|(name, value)| name == "single" && value == "two.pdf"));

        assert!(dom.reset_form(form));
        assert!(dom.files(file).is_empty());
        assert_eq!(dom.value(file), Some(String::new()));
        assert_eq!(dom.control_validity(file), Some(false));
    }

    #[test]
    fn selection_caret_insert_and_delete_edit_the_value() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"t\" name=\"t\" value=\"hello\"><input id=\"ro\" readonly value=\"x\"><input id=\"chk\" type=\"checkbox\"></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let input = dom.get_element_by_id("t").unwrap();
        let readonly = dom.get_element_by_id("ro").unwrap();
        let checkbox = dom.get_element_by_id("chk").unwrap();
        assert_eq!(dom.selection(input), Some(Selection::caret(5)));
        assert_eq!(dom.selection(readonly), None);
        assert_eq!(dom.selection(checkbox), None);

        let events = Rc::new(RefCell::new(Vec::<String>::new()));
        let before_sink = events.clone();
        dom.add_event_listener(form, "beforeinput", false, move |event, _| {
            before_sink.borrow_mut().push(format!(
                "before:{}",
                event.detail.clone().unwrap_or_default()
            ));
        });
        let input_sink = events.clone();
        dom.add_event_listener(form, "input", false, move |event, _| {
            input_sink.borrow_mut().push(format!(
                "input:{}",
                event.detail.clone().unwrap_or_default()
            ));
        });

        assert!(dom.set_selection(input, 1, 4));
        assert_eq!(dom.selection(input), Some(Selection::range(1, 4)));
        assert!(dom.insert_text(input, "i"));
        assert_eq!(dom.value(input), Some("hio".to_string()));
        assert_eq!(dom.selection(input), Some(Selection::caret(2)));
        assert_eq!(
            *events.borrow(),
            vec!["before:insertText".to_string(), "input:hio".to_string()]
        );

        assert!(dom.delete_backward(input));
        assert_eq!(dom.value(input), Some("ho".to_string()));
        assert_eq!(dom.selection(input), Some(Selection::caret(1)));
        assert!(dom.delete_forward(input));
        assert_eq!(dom.value(input), Some("h".to_string()));
        assert_eq!(dom.selection(input), Some(Selection::caret(1)));
        assert!(!dom.delete_forward(input), "nothing after the caret");

        assert!(dom.select_all(input));
        assert_eq!(dom.selection(input), Some(Selection::range(0, 1)));
        assert!(dom.delete_backward(input), "deletes the selection");
        assert_eq!(dom.value(input), Some(String::new()));
        assert!(!dom.insert_text(readonly, "y"));
        assert!(!dom.set_selection(readonly, 0, 0));

        let blocked = Rc::new(RefCell::new(0usize));
        let blocked_sink = blocked.clone();
        dom.add_event_listener(input, "beforeinput", false, move |event, _| {
            *blocked_sink.borrow_mut() += 1;
            event.prevent_default();
        });
        assert!(!dom.insert_text(input, "z"));
        assert_eq!(dom.value(input), Some(String::new()));
        assert_eq!(*blocked.borrow(), 1);
    }

    #[test]
    fn ime_composition_events_and_commit_insert_text() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><textarea id=\"a\" name=\"a\">ab</textarea><input id=\"ro\" readonly value=\"x\"></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let area = dom.get_element_by_id("a").unwrap();
        let readonly = dom.get_element_by_id("ro").unwrap();
        let events = Rc::new(RefCell::new(Vec::<String>::new()));
        let data_events = Rc::new(RefCell::new(Vec::<String>::new()));
        for kind in ["compositionstart", "compositionupdate", "compositionend", "input"] {
            let sink = events.clone();
            dom.add_event_listener(form, kind, false, move |event, _| {
                sink.borrow_mut()
                    .push(format!("{}:{}", event.kind, event.detail.clone().unwrap_or_default()));
            });
        }
        for kind in ["compositionstart", "compositionupdate", "compositionend"] {
            let sink = data_events.clone();
            dom.add_event_listener(form, kind, false, move |event, _| {
                sink.borrow_mut()
                    .push(format!("{}:{}", event.kind, event.data.clone().unwrap_or_default()));
            });
        }

        assert!(!dom.composition_update(area, "x"), "not composing yet");
        assert!(dom.composition_start(area));
        assert_eq!(dom.composition_text(area), Some(String::new()));
        assert!(dom.composition_update(area, "に"));
        assert!(dom.composition_update(area, "日本"));
        assert_eq!(dom.composition_text(area), Some("日本".to_string()));
        assert_eq!(dom.value(area), Some("ab".to_string()), "preedit is not committed");
        assert!(dom.composition_commit(area, "日本"));
        assert_eq!(dom.composition_text(area), None);
        assert_eq!(dom.value(area), Some("ab日本".to_string()));
        assert_eq!(dom.selection(area), Some(Selection::caret(4)));
        assert_eq!(
            *events.borrow(),
            vec![
                "compositionstart:".to_string(),
                "compositionupdate:に".to_string(),
                "compositionupdate:日本".to_string(),
                "compositionend:日本".to_string(),
                "input:ab日本".to_string(),
            ]
        );
        assert_eq!(
            *data_events.borrow(),
            vec![
                "compositionstart:".to_string(),
                "compositionupdate:に".to_string(),
                "compositionupdate:日本".to_string(),
                "compositionend:日本".to_string(),
            ]
        );

        events.borrow_mut().clear();
        data_events.borrow_mut().clear();
        assert!(dom.composition_start(area));
        assert!(dom.composition_update(area, "かな"));
        assert!(dom.composition_cancel(area));
        assert_eq!(dom.composition_text(area), None);
        assert_eq!(dom.value(area), Some("ab日本".to_string()));
        assert_eq!(
            *events.borrow(),
            vec![
                "compositionstart:".to_string(),
                "compositionupdate:かな".to_string(),
                "compositionend:".to_string(),
            ]
        );
        assert_eq!(
            *data_events.borrow(),
            vec![
                "compositionstart:".to_string(),
                "compositionupdate:かな".to_string(),
                "compositionend:".to_string(),
            ]
        );
        assert!(!dom.composition_commit(area, "x"));
        assert!(!dom.composition_start(readonly));
    }

    #[test]
    fn blur_commits_and_ends_live_composition() {
        let mut dom = Dom::parse("<input id=\"a\" value=\"ab\"><input id=\"b\">");
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        assert!(dom.focus(a));
        assert!(dom.composition_start(a));
        assert!(dom.composition_update(a, "かな"));
        assert!(dom.focus(b), "moving focus blurs a");
        assert_eq!(dom.composition_text(a), None, "composition ended on blur");
        assert_eq!(dom.value(a), Some("abかな".to_string()), "preedit committed");
    }

    #[test]
    fn focusin_and_focusout_bubble_with_related_target() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"a\" name=\"a\"><input id=\"c\" name=\"c\"></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let a = dom.get_element_by_id("a").unwrap();
        let c = dom.get_element_by_id("c").unwrap();
        let seen = Rc::new(RefCell::new(Vec::<String>::new()));
        for kind in ["focus", "blur", "focusin", "focusout"] {
            let sink = seen.clone();
            dom.add_event_listener(form, kind, false, move |event, _| {
                sink.borrow_mut().push(format!(
                    "form:{}:target={:?}:related={:?}",
                    event.kind, event.target, event.related_target
                ));
            });
        }
        for kind in ["focus", "blur"] {
            let sink = seen.clone();
            dom.add_event_listener(a, kind, false, move |event, _| {
                sink.borrow_mut().push(format!("a:{}", event.kind));
            });
        }

        assert!(dom.focus(a));
        assert!(dom.focus(c));
        assert!(dom.blur());
        assert_eq!(
            *seen.borrow(),
            vec![
                "a:focus".to_string(),
                format!("form:focusin:target=Some({a}):related=None"),
                "a:blur".to_string(),
                format!("form:focusout:target=Some({a}):related=Some({c})"),
                format!("form:focusin:target=Some({c}):related=Some({a})"),
                format!("form:focusout:target=Some({c}):related=None"),
            ],
            "focus/blur stay non-bubbling; focusin/focusout bubble with relatedTarget"
        );
    }

    #[test]
    fn key_down_edits_caret_commits_and_moves_focus() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"t\" name=\"t\" value=\"ab\"><input id=\"u\" name=\"u\"></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let input = dom.get_element_by_id("t").unwrap();
        let other = dom.get_element_by_id("u").unwrap();
        let events = Rc::new(RefCell::new(Vec::<String>::new()));
        let input_sink = events.clone();
        dom.add_event_listener(form, "input", false, move |event, _| {
            input_sink.borrow_mut().push(format!(
                "input:{}",
                event.detail.clone().unwrap_or_default()
            ));
        });
        let change_sink = events.clone();
        dom.add_event_listener(form, "change", false, move |event, _| {
            change_sink.borrow_mut().push(format!(
                "change:{}",
                event.detail.clone().unwrap_or_default()
            ));
        });

        assert!(dom.focus(input));
        assert_eq!(dom.selection(input), Some(Selection::caret(2)));
        dom.key_down(input, "Home", Modifiers::default());
        assert_eq!(dom.selection(input), Some(Selection::caret(0)));
        dom.key_down(input, "z", Modifiers::default());
        assert_eq!(dom.value(input), Some("zab".to_string()));
        assert_eq!(dom.selection(input), Some(Selection::caret(1)));
        dom.key_down(input, "ArrowRight", Modifiers::default());
        assert_eq!(dom.selection(input), Some(Selection::caret(2)));
        dom.key_down(input, "Backspace", Modifiers::default());
        assert_eq!(dom.value(input), Some("zb".to_string()));
        dom.key_down(input, "Delete", Modifiers::default());
        assert_eq!(dom.value(input), Some("z".to_string()));
        dom.key_down(input, "End", Modifiers::default());
        dom.key_down(input, "x", Modifiers::default());
        assert_eq!(dom.value(input), Some("zx".to_string()));
        assert_eq!(
            *events.borrow(),
            vec![
                "input:zab".to_string(),
                "input:zb".to_string(),
                "input:z".to_string(),
                "input:zx".to_string(),
            ]
        );

        dom.key_down(input, "a", Modifiers::default().ctrl());
        assert_eq!(dom.selection(input), Some(Selection::range(0, 2)));
        dom.key_down(input, "Backspace", Modifiers::default());
        assert_eq!(dom.value(input), Some(String::new()));
        dom.key_down(input, "q", Modifiers::default());
        dom.key_down(input, "r", Modifiers::default());
        dom.key_down(input, "z", Modifiers::default().ctrl());
        assert_eq!(dom.value(input), Some("qr".to_string()), "ctrl chords do not type");
        dom.key_down(input, "Enter", Modifiers::default());
        assert_eq!(events.borrow().last().map(String::as_str), Some("change:qr"));

        assert!(dom.composition_start(input));
        dom.key_down(input, "w", Modifiers::default());
        assert_eq!(dom.value(input), Some("qr".to_string()), "IME owns key input");
        assert!(dom.composition_cancel(input));

        dom.key_down(input, "Tab", Modifiers::default());
        assert_eq!(dom.active_element(), Some(other));
        dom.key_down(other, "Tab", Modifiers::default().shift());
        assert_eq!(dom.active_element(), Some(input));

        let block = Rc::new(RefCell::new(false));
        let block_flag = block.clone();
        dom.add_event_listener(form, "keydown", false, move |event, _| {
            if *block_flag.borrow() && event.key.as_deref() == Some("Backspace") {
                event.prevent_default();
            }
        });
        *block.borrow_mut() = true;
        dom.key_down(input, "Backspace", Modifiers::default());
        assert_eq!(dom.value(input), Some("qr".to_string()), "preventDefault cancels the edit");

        let up_seen = Rc::new(RefCell::new(Vec::<String>::new()));
        let up_sink = up_seen.clone();
        dom.add_event_listener(form, "keyup", false, move |event, _| {
            up_sink.borrow_mut().push(format!(
                "{}:{}{}",
                event.key.clone().unwrap_or_default(),
                if event.modifiers.shift { "S" } else { "-" },
                if event.modifiers.ctrl { "C" } else { "-" }
            ));
        });
        dom.key_up(input, "Enter", Modifiers::default().shift());
        assert_eq!(*up_seen.borrow(), vec!["Enter:S-".to_string()]);
    }

    #[test]
    fn validity_state_flags_cover_email_url_pattern_range_step_and_custom() {
        let mut dom = Dom::parse(
            "<form id=\"f\">\
               <input id=\"email\" type=\"email\" value=\"a@b.c\">\
               <input id=\"url\" type=\"url\" value=\"https://example.com/x\">\
               <input id=\"code\" pattern=\"[a-z]+\" value=\"abc\">\
               <input id=\"num\" type=\"number\" min=\"0\" max=\"10\" step=\"2\" value=\"4\">\
               <input id=\"ro\" readonly required>\
               <button id=\"btn\">B</button>\
               <div id=\"plain\"></div>\
             </form>",
        );
        let email = dom.get_element_by_id("email").unwrap();
        let url = dom.get_element_by_id("url").unwrap();
        let code = dom.get_element_by_id("code").unwrap();
        let num = dom.get_element_by_id("num").unwrap();
        let readonly = dom.get_element_by_id("ro").unwrap();
        let button = dom.get_element_by_id("btn").unwrap();
        let plain = dom.get_element_by_id("plain").unwrap();

        assert!(dom.validity(email).unwrap().valid());
        dom.set_value(email, "not-an-address");
        let state = dom.validity(email).unwrap();
        assert!(state.type_mismatch && !state.valid());
        assert_eq!(dom.control_validity(email), Some(false));
        dom.set_value(email, "a@b");
        assert!(dom.validity(email).unwrap().valid());
        dom.set_attribute(email, "multiple", "").unwrap();
        dom.set_value(email, "a@b, bad");
        assert!(dom.validity(email).unwrap().type_mismatch);
        dom.set_value(email, "a@b, c@d");
        assert!(dom.validity(email).unwrap().valid());

        assert!(dom.validity(url).unwrap().valid());
        dom.set_value(url, "not a url");
        assert!(dom.validity(url).unwrap().type_mismatch);
        dom.set_value(url, "http://");
        assert!(dom.validity(url).unwrap().type_mismatch);
        dom.set_value(url, "mailto:a@b");
        assert!(dom.validity(url).unwrap().valid());

        dom.set_value(code, "ABC");
        assert!(dom.validity(code).unwrap().pattern_mismatch);
        dom.set_value(code, "abc");
        assert!(dom.validity(code).unwrap().valid());
        assert!(dom.set_custom_validity(code, "taken"));
        assert!(!dom.set_custom_validity(code, "taken"), "unchanged message");
        let state = dom.validity(code).unwrap();
        assert!(state.custom_error && !state.valid());
        assert_eq!(dom.control_validity(code), Some(false));
        assert!(dom.set_custom_validity(code, ""));
        assert!(dom.validity(code).unwrap().valid());
        assert!(!dom.set_custom_validity(plain, "nope"));

        assert!(dom.validity(num).unwrap().valid(), "4 is 0 + 2*2");
        dom.set_value(num, "5");
        assert!(dom.validity(num).unwrap().step_mismatch);
        dom.set_value(num, "11");
        assert!(dom.validity(num).unwrap().range_overflow);
        dom.set_value(num, "-1");
        assert!(dom.validity(num).unwrap().range_underflow);
        dom.set_value(num, "abc");
        assert!(dom.validity(num).unwrap().bad_input);
        dom.set_attribute(num, "step", "any").unwrap();
        dom.set_value(num, "5");
        assert!(dom.validity(num).unwrap().valid());

        assert_eq!(dom.validity(readonly), None);
        assert_eq!(dom.validity(button), None);
        assert_eq!(dom.validity(plain), None);
    }

    #[test]
    fn check_and_report_validity_dispatch_invalid_events() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"a\" name=\"a\" required><input id=\"b\" name=\"b\" required></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let invalid = Rc::new(RefCell::new(Vec::<String>::new()));
        for (label, node) in [("a", a), ("b", b)] {
            let sink = invalid.clone();
            let label = label.to_string();
            dom.add_event_listener(node, "invalid", false, move |event, _| {
                assert!(!event.bubbles, "invalid does not bubble");
                sink.borrow_mut().push(label.clone());
            });
        }

        assert!(!dom.check_validity(a));
        assert_eq!(*invalid.borrow(), vec!["a".to_string()]);
        dom.set_value(a, "ok");
        assert!(!dom.report_validity(form));
        assert_eq!(
            *invalid.borrow(),
            vec!["a".to_string(), "b".to_string()],
            "reportValidity fires invalid on the first invalid control"
        );
        assert!(!dom.check_validity(form));
        assert_eq!(
            *invalid.borrow(),
            vec![
                "a".to_string(),
                "b".to_string(),
                "b".to_string()
            ],
            "checkValidity fires invalid on every invalid control"
        );
        dom.set_value(b, "ok");
        assert!(dom.check_validity(form));
        assert!(dom.report_validity(form));

        assert!(dom.set_custom_validity(b, "already taken"));
        assert_eq!(dom.form_validity(form), Some(false));
        assert!(!dom.check_validity(form));
        assert_eq!(invalid.borrow().last().map(String::as_str), Some("b"));
        assert!(dom.reset_form(form));
        assert!(
            !dom.validity(b).unwrap().custom_error,
            "reset clears custom validity"
        );
        assert!(dom.validity(b).unwrap().value_missing);
    }

    #[test]
    fn submitter_name_value_enctype_target_choose_the_submission() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/save\" method=\"post\" enctype=\"multipart/form-data\" target=\"main\">\
               <input name=\"title\" value=\"a b\">\
               <button id=\"go\" name=\"go\" value=\"send\">Go</button>\
               <input id=\"plain\" type=\"submit\" name=\"alt\" value=\"Send\" formenctype=\"text/plain\" formtarget=\"_blank\">\
             </form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let plain = dom.get_element_by_id("plain").unwrap();
        let submission = dom.submit_form(form).unwrap();
        assert_eq!(submission.enctype, "multipart/form-data");
        assert_eq!(submission.target, "main");
        assert_eq!(
            submission.data,
            vec![("title".to_string(), "a b".to_string())],
            "a plain submit has no submitter entry"
        );
        let submission = dom.submit_form_with(form, Some(go)).unwrap();
        assert_eq!(submission.enctype, "multipart/form-data");
        assert_eq!(submission.target, "main");
        assert_eq!(
            submission.data,
            vec![
                ("title".to_string(), "a b".to_string()),
                ("go".to_string(), "send".to_string()),
            ]
        );
        let submission = dom.submit_form_with(form, Some(plain)).unwrap();
        assert_eq!(submission.enctype, "text/plain");
        assert_eq!(submission.target, "_blank");
        assert_eq!(
            submission.data.last().cloned(),
            Some(("alt".to_string(), "Send".to_string()))
        );
        dom.set_attribute(form, "enctype", "bogus").unwrap();
        assert_eq!(
            dom.submit_form(form).unwrap().enctype,
            "application/x-www-form-urlencoded",
            "an unknown enctype falls back to the default"
        );

        let submitted = Rc::new(RefCell::new(0usize));
        let sink = submitted.clone();
        dom.add_event_listener(form, "submit", false, move |_, _| {
            *sink.borrow_mut() += 1;
        });
        dom.click(go);
        assert_eq!(*submitted.borrow(), 1, "click submits with the button");
    }

    #[test]
    fn submission_encodes_urlencoded_multipart_and_text_plain_bodies() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/save\" method=\"post\"><input name=\"title\" value=\"a b&amp;c=d\"><input name=\"empty\" value=\"\"><input name=\"u\" value=\"日本\"><button id=\"go\" name=\"go\" value=\"send\">Go</button></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let submission = dom.submit_form_with(form, Some(go)).unwrap();
        assert_eq!(submission.enctype, "application/x-www-form-urlencoded");
        assert_eq!(
            submission.to_urlencoded(),
            "title=a+b%26c%3Dd&empty=&u=%E6%97%A5%E6%9C%AC&go=send"
        );
        assert_eq!(submission.encode("BOUND"), submission.to_urlencoded());
        assert_eq!(
            submission.content_type("BOUND"),
            "application/x-www-form-urlencoded"
        );
        assert_eq!(
            submission.to_text_plain(),
            "title=a b&c=d\r\nempty=\r\nu=日本\r\ngo=send\r\n"
        );

        let multipart = FormSubmission {
            action: "/save".to_string(),
            method: "post".to_string(),
            enctype: "multipart/form-data".to_string(),
            target: String::new(),
            data: vec![
                ("title".to_string(), "a b".to_string()),
                ("a\"b".to_string(), "line1\nline2".to_string()),
            ],
        };
        assert_eq!(
            multipart.content_type("BOUND"),
            "multipart/form-data; boundary=BOUND"
        );
        assert_eq!(
            multipart.to_multipart("BOUND"),
            "--BOUND\r\nContent-Disposition: form-data; name=\"title\"\r\n\r\na b\r\n\
             --BOUND\r\nContent-Disposition: form-data; name=\"a%22b\"\r\n\r\nline1\nline2\r\n\
             --BOUND--\r\n"
        );
        assert_eq!(multipart.encode("BOUND"), multipart.to_multipart("BOUND"));
    }

    #[test]
    fn beforeinput_and_input_carry_input_type_and_data() {
        let mut dom = Dom::parse("<form id=\"f\"><input id=\"t\" name=\"t\" value=\"ab\"></form>");
        let form = dom.get_element_by_id("f").unwrap();
        let input = dom.get_element_by_id("t").unwrap();
        let events = Rc::new(RefCell::new(Vec::<String>::new()));
        for kind in ["beforeinput", "input"] {
            let sink = events.clone();
            dom.add_event_listener(form, kind, false, move |event, _| {
                sink.borrow_mut().push(format!(
                    "{}:{}:{:?}:{:?}:{:?}",
                    event.kind,
                    event.detail.clone().unwrap_or_default(),
                    event.input_type,
                    event.data,
                    event.target
                ));
            });
        }
        assert!(dom.set_selection(input, 1, 1));
        assert!(dom.insert_text(input, "XY"));
        assert!(dom.delete_backward(input));
        assert!(dom.composition_start(input));
        assert!(dom.composition_update(input, "日"));
        assert!(dom.composition_commit(input, "日"));
        let target = format!("Some({input})");
        assert_eq!(dom.value(input), Some("aX日b".to_string()));
        assert_eq!(
            *events.borrow(),
            vec![
                format!("beforeinput:insertText:Some(\"insertText\"):Some(\"XY\"):{target}"),
                format!("input:aXYb:Some(\"insertText\"):Some(\"XY\"):{target}"),
                format!("beforeinput:deleteContentBackward:Some(\"deleteContentBackward\"):None:{target}"),
                format!("input:aXb:Some(\"deleteContentBackward\"):None:{target}"),
                format!("beforeinput:insertCompositionText:Some(\"insertCompositionText\"):Some(\"日\"):{target}"),
                format!("input:aX日b:Some(\"insertCompositionText\"):Some(\"日\"):{target}"),
            ],
            "input events carry inputType and data and keep the original target"
        );
    }

    #[test]
    fn form_data_object_supports_listed_mutations_and_encoding() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input name=\"a\" value=\"1\"><input name=\"b\" value=\"2\"><input name=\"a\" value=\"3\"><input id=\"file\" name=\"file\" type=\"file\" multiple><button id=\"go\" name=\"go\" value=\"send\">Go</button></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let file = dom.get_element_by_id("file").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        assert!(dom.set_files(file, &["x.txt", "y.txt"]));

        let data = dom.form_data_object(form);
        assert_eq!(
            data.entries(),
            &[
                ("a".to_string(), "1".to_string()),
                ("b".to_string(), "2".to_string()),
                ("a".to_string(), "3".to_string()),
                ("file".to_string(), "x.txt".to_string()),
                ("file".to_string(), "y.txt".to_string()),
            ]
        );
        assert_eq!(data.get("a"), Some("1"));
        assert_eq!(data.get_all("a"), vec!["1", "3"]);
        assert_eq!(data.get_all("file"), vec!["x.txt", "y.txt"]);
        assert!(data.has("file") && !data.has("missing"));
        assert_eq!(data.len(), 5);
        assert_eq!(
            data.to_urlencoded(),
            "a=1&b=2&a=3&file=x.txt&file=y.txt"
        );
        let with_submitter = dom.form_data_object_with(form, Some(go));
        assert_eq!(with_submitter.get("go"), Some("send"));
        assert_eq!(with_submitter.len(), 6);

        let mut edited = data.clone();
        edited.set("a", "9");
        assert_eq!(edited.get_all("a"), vec!["9"]);
        assert_eq!(
            edited.entries(),
            &[
                ("a".to_string(), "9".to_string()),
                ("b".to_string(), "2".to_string()),
                ("file".to_string(), "x.txt".to_string()),
                ("file".to_string(), "y.txt".to_string()),
            ]
        );
        edited.append("a", "10");
        assert_eq!(edited.get_all("a"), vec!["9", "10"]);
        edited.set("new", "v");
        assert_eq!(edited.get("new"), Some("v"));
        assert!(edited.delete("b"));
        assert!(!edited.delete("missing"));
        assert!(!edited.has("b"));
        assert_eq!(edited.into_entries().len(), 5);

        let mut empty = FormData::new();
        assert!(empty.is_empty());
        empty.append("k", "a b");
        assert_eq!(empty.to_urlencoded(), "k=a+b");
    }

    #[test]
    fn fieldset_legend_stays_enabled_and_optgroups_disable_options() {
        let mut dom = Dom::parse(
            "<form id=\"f\">\
               <fieldset disabled><legend><input id=\"l1\" name=\"l1\"></legend><input id=\"in\" name=\"in\"></fieldset>\
               <fieldset disabled><input id=\"before\" name=\"before\"><legend><input id=\"l2\" name=\"l2\"></legend></fieldset>\
               <select id=\"s\" name=\"s\"><optgroup disabled><option id=\"o1\" value=\"1\">One</option></optgroup><option id=\"o2\" value=\"2\">Two</option></select>\
               <select id=\"dead\" name=\"dead\"><optgroup disabled><option value=\"x\">X</option></optgroup></select>\
             </form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let l1 = dom.get_element_by_id("l1").unwrap();
        let inside = dom.get_element_by_id("in").unwrap();
        let before = dom.get_element_by_id("before").unwrap();
        let l2 = dom.get_element_by_id("l2").unwrap();
        let select = dom.get_element_by_id("s").unwrap();
        let o1 = dom.get_element_by_id("o1").unwrap();
        let o2 = dom.get_element_by_id("o2").unwrap();
        let dead = dom.get_element_by_id("dead").unwrap();

        assert!(!dom.is_disabled(l1), "the first legend's input stays enabled");
        assert!(dom.is_focusable(l1));
        assert!(dom.is_disabled(inside));
        assert!(!dom.is_focusable(inside));
        assert!(dom.is_disabled(before), "content before the legend is disabled");
        assert!(!dom.is_disabled(l2), "the first legend is found after siblings");
        assert!(dom.is_disabled(o1), "a disabled optgroup disables its options");
        assert!(!dom.is_disabled(o2));

        assert_eq!(dom.selected_values(select), vec!["2".to_string()]);
        assert_eq!(dom.selected_index(select), Some(1));
        assert!(!dom.set_selected_index(select, Some(0)), "disabled option");
        assert!(!dom.set_selected_index(select, Some(1)), "already selected");
        assert!(dom.set_selected_index(select, None));
        assert!(dom.selected_values(select).is_empty());
        assert_eq!(dom.selected_index(select), None);
        assert_eq!(dom.value(select), None);
        assert!(!dom.form_data(form).iter().any(|(name, _)| name == "s"));
        assert!(dom.set_selected_index(select, Some(1)));
        assert_eq!(dom.selected_values(select), vec!["2".to_string()]);
        assert_eq!(dom.selected_index(select), Some(1));
        assert!(!dom.set_selected_index(select, Some(9)), "out of range");

        assert!(dom.selected_values(dead).is_empty());
        assert_eq!(dom.selected_index(dead), None);
        assert_eq!(dom.value(dead), None);

        let data = dom.form_data(form);
        assert!(data.contains(&("l1".to_string(), String::new())));
        assert!(data.contains(&("l2".to_string(), String::new())));
        assert!(!data.iter().any(|(name, _)| name == "in" || name == "before"));
        assert!(data.contains(&("s".to_string(), "2".to_string())));
    }

    #[test]
    fn reset_form_clears_associated_outside_controls_and_all_state() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"a\" name=\"a\" value=\"orig\"><input id=\"c\" type=\"checkbox\" name=\"c\" checked><input id=\"file\" name=\"doc\" type=\"file\"><textarea id=\"t\" name=\"t\">txt</textarea></form>\
             <input id=\"out\" name=\"out\" form=\"f\" value=\"ext\"><input id=\"other\" name=\"other\" value=\"keep\">",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let a = dom.get_element_by_id("a").unwrap();
        let checkbox = dom.get_element_by_id("c").unwrap();
        let file = dom.get_element_by_id("file").unwrap();
        let textarea = dom.get_element_by_id("t").unwrap();
        let out = dom.get_element_by_id("out").unwrap();
        let other = dom.get_element_by_id("other").unwrap();

        dom.set_value(a, "changed");
        dom.set_checked(checkbox, false);
        dom.set_files(file, &["p.pdf"]);
        dom.set_selection(textarea, 0, 2);
        dom.composition_start(textarea);
        dom.composition_update(textarea, "か");
        dom.set_custom_validity(a, "taken");
        dom.set_value(out, "changed-out");
        dom.set_value(other, "changed-other");
        dom.focus(a);
        dom.edit_value(a, "dirty");
        assert_eq!(dom.composition_text(textarea), Some("か".to_string()));
        assert_eq!(dom.value(out), Some("changed-out".to_string()));

        let change_seen = Rc::new(RefCell::new(Vec::<String>::new()));
        let sink = change_seen.clone();
        dom.add_event_listener(form, "change", false, move |event, _| {
            sink.borrow_mut().push(event.detail.clone().unwrap_or_default());
        });
        assert!(dom.reset_form(form));
        assert_eq!(dom.value(a), Some("orig".to_string()));
        assert!(dom.checked(checkbox));
        assert!(dom.files(file).is_empty());
        assert_eq!(dom.value(file), Some(String::new()));
        assert_eq!(dom.value(textarea), Some("txt".to_string()));
        assert_eq!(dom.composition_text(textarea), None);
        assert_eq!(dom.selection(textarea), Some(Selection::caret(3)));
        assert!(dom.validity(a).unwrap().valid(), "custom validity cleared");
        assert_eq!(dom.value(out), Some("ext".to_string()), "form= control outside resets");
        assert_eq!(
            dom.value(other),
            Some("changed-other".to_string()),
            "an unrelated control keeps its state"
        );
        dom.blur();
        assert!(change_seen.borrow().is_empty(), "reset cleared the dirty flag");

        let blocked = Rc::new(RefCell::new(false));
        let flag = blocked.clone();
        dom.add_event_listener(form, "reset", false, move |event, _| {
            *flag.borrow_mut() = true;
            event.prevent_default();
        });
        dom.set_value(out, "blocked");
        assert!(!dom.reset_form(form));
        assert!(*blocked.borrow());
        assert_eq!(dom.value(out), Some("blocked".to_string()));
    }

    #[test]
    fn submission_request_appends_get_queries_and_post_bodies() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/search\" method=\"get\"><input name=\"q\" value=\"a b\"><input name=\"lang\" value=\"en\"><button id=\"go\" name=\"go\" value=\"1\">Go</button></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let request = dom.submit_form_with(form, Some(go)).unwrap().to_request("BOUND");
        assert_eq!(request.method, "GET");
        assert_eq!(request.url, "/search?q=a+b&lang=en&go=1");
        assert_eq!(request.body, "");
        assert_eq!(request.content_type, "");

        dom.set_attribute(form, "action", "/search?x=1#top").unwrap();
        let request = dom
            .submit_form_with(form, Some(go))
            .unwrap()
            .to_request("BOUND");
        assert_eq!(request.url, "/search?x=1&q=a+b&lang=en&go=1#top");
        dom.set_attribute(form, "action", "/search?x=1&#top").unwrap();
        let request = dom
            .submit_form_with(form, Some(go))
            .unwrap()
            .to_request("BOUND");
        assert_eq!(request.url, "/search?x=1&q=a+b&lang=en&go=1#top");

        dom.set_attribute(form, "method", "post").unwrap();
        dom.set_attribute(form, "enctype", "multipart/form-data").unwrap();
        dom.set_attribute(form, "action", "/save").unwrap();
        let submission = dom.submit_form_with(form, Some(go)).unwrap();
        let request = submission.to_request("BOUND");
        assert_eq!(request.method, "POST");
        assert_eq!(request.url, "/save");
        assert_eq!(request.content_type, "multipart/form-data; boundary=BOUND");
        assert!(request.body.contains("name=\"q\"\r\n\r\na b\r\n"));
        assert!(request.body.ends_with("--BOUND--\r\n"));

        let empty = FormSubmission {
            action: "/plain".to_string(),
            method: "get".to_string(),
            enctype: DEFAULT_ENCTYPE.to_string(),
            target: String::new(),
            data: Vec::new(),
        };
        let request = empty.to_request("BOUND");
        assert_eq!(request.method, "GET");
        assert_eq!(request.url, "/plain");
    }

    #[test]
    fn form_state_pseudo_classes_follow_live_dom() {
        let mut dom = Dom::parse(
            "<form id=\"f\">\
               <input id=\"req\" required>\
               <input id=\"b\" type=\"number\" min=\"0\" max=\"10\" value=\"5\">\
               <input id=\"c\" type=\"number\" min=\"0\" max=\"10\" value=\"20\">\
               <input id=\"ro\" readonly value=\"x\">\
               <textarea id=\"t\"></textarea>\
               <div id=\"ed\" contenteditable=\"true\"></div>\
               <button id=\"btn\">B</button>\
             </form>",
        );
        let req = dom.get_element_by_id("req").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let c = dom.get_element_by_id("c").unwrap();
        let ro = dom.get_element_by_id("ro").unwrap();
        let textarea = dom.get_element_by_id("t").unwrap();
        let editable = dom.get_element_by_id("ed").unwrap();
        let button = dom.get_element_by_id("btn").unwrap();

        assert!(dom.matches(req, "input:required"));
        assert!(!dom.matches(b, "input:required"));
        assert!(dom.matches(b, "input:optional"));
        assert_eq!(dom.query_selector("input:required"), Some(req));
        assert!(dom.matches(textarea, "textarea:optional"));

        assert!(dom.matches(b, ":in-range"));
        assert!(dom.matches(c, ":out-of-range"));
        assert!(!dom.matches(c, ":in-range"));
        assert!(!dom.matches(req, ":in-range"));
        dom.set_value(c, "3");
        assert!(dom.matches(c, ":in-range"));
        assert!(!dom.matches(c, ":out-of-range"));

        assert!(dom.matches(req, ":read-write"));
        assert!(dom.matches(textarea, ":read-write"));
        assert!(dom.matches(editable, ":read-write"));
        assert!(dom.matches(ro, ":read-only"));
        assert!(!dom.matches(ro, ":read-write"));

        assert!(dom.matches(button, ":enabled"));
        assert!(!dom.matches(button, ":disabled"));
        dom.set_attribute(button, "disabled", "").unwrap();
        assert!(dom.matches(button, ":disabled"));
        assert!(!dom.matches(button, ":enabled"));
        assert!(!dom.matches(button, ":read-write"));
        assert!(dom.matches(button, ":read-only"));
    }

    #[test]
    fn click_at_carries_coordinates_and_applies_defaults() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><label id=\"l\" for=\"c\">L</label><input id=\"c\" type=\"checkbox\"><button id=\"go\" type=\"submit\">Go</button></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let label = dom.get_element_by_id("l").unwrap();
        let checkbox = dom.get_element_by_id("c").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let clicks = Rc::new(RefCell::new(Vec::<String>::new()));
        let sink = clicks.clone();
        dom.add_event_listener(form, "click", false, move |event, _| {
            sink.borrow_mut().push(format!(
                "{:?}:{},{}:{}:{}",
                event.target, event.client_x, event.client_y, event.button, event.buttons
            ));
        });

        let event = dom.click_at(checkbox, 12, 34, 0);
        assert_eq!((event.client_x, event.client_y), (12, 34));
        assert_eq!((event.button, event.buttons), (0, 1));
        assert!(dom.checked(checkbox));
        assert_eq!(
            *clicks.borrow(),
            vec![format!("Some({checkbox}):12,34:0:1")]
        );

        clicks.borrow_mut().clear();
        dom.click_at(label, 5, 6, 2);
        assert!(!dom.checked(checkbox), "label activation toggles the checkbox");
        assert_eq!(
            *clicks.borrow(),
            vec![
                format!("Some({label}):5,6:2:4"),
                format!("Some({checkbox}):5,6:2:4"),
            ],
            "label activation forwards the pointer fields"
        );

        let blocked = Rc::new(RefCell::new(false));
        let flag = blocked.clone();
        dom.add_event_listener(checkbox, "click", false, move |event, _| {
            if event.button == 1 {
                *flag.borrow_mut() = true;
                event.prevent_default();
            }
        });
        dom.click_at(checkbox, 0, 0, 1);
        assert!(*blocked.borrow());
        assert!(!dom.checked(checkbox), "preventDefault keeps the checkbox unchecked");

        let submitted = Rc::new(RefCell::new(0usize));
        let submit_sink = submitted.clone();
        dom.add_event_listener(form, "submit", false, move |_, _| {
            *submit_sink.borrow_mut() += 1;
        });
        dom.click_at(go, 3, 4, 0);
        assert_eq!(*submitted.borrow(), 1);
    }

    #[test]
    fn submit_event_carries_submitter_and_image_coordinates() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/save\"><input name=\"q\" value=\"hi\"><button id=\"go\" name=\"go\" value=\"send\" type=\"submit\">Go</button><input id=\"pic\" type=\"image\" name=\"pos\"><input id=\"noname\" type=\"image\"></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let pic = dom.get_element_by_id("pic").unwrap();
        let noname = dom.get_element_by_id("noname").unwrap();
        let events = Rc::new(RefCell::new(Vec::<String>::new()));
        let sink = events.clone();
        dom.add_event_listener(form, "submit", false, move |event, _| {
            sink.borrow_mut().push(format!("{:?}", event.submitter));
        });

        let submission = dom.submit_form_with(form, Some(go)).unwrap();
        assert_eq!(
            submission.data,
            vec![
                ("q".to_string(), "hi".to_string()),
                ("go".to_string(), "send".to_string()),
            ]
        );
        assert_eq!(*events.borrow(), vec![format!("Some({go})")]);

        let submission = dom.submit_form_at(form, pic, 12, 34).unwrap();
        assert_eq!(
            submission.data,
            vec![
                ("q".to_string(), "hi".to_string()),
                ("pos.x".to_string(), "12".to_string()),
                ("pos.y".to_string(), "34".to_string()),
            ]
        );
        assert_eq!(events.borrow().last(), Some(&format!("Some({pic})")));

        let submission = dom.submit_form_at(form, noname, 5, 6).unwrap();
        assert_eq!(
            submission.data,
            vec![("q".to_string(), "hi".to_string())],
            "an unnamed image adds no entries"
        );
        assert_eq!(events.borrow().last(), Some(&format!("Some({noname})")));

        events.borrow_mut().clear();
        dom.click_at(pic, 7, 8, 0);
        assert_eq!(events.borrow().last(), Some(&format!("Some({pic})")));

        let object = dom.form_data_object_with(form, Some(pic));
        assert_eq!(object.get("pos.x"), Some("0"), "no click point defaults to 0,0");
        assert_eq!(object.get("pos.y"), Some("0"));

        let submission = dom.submit_form(form).unwrap();
        assert_eq!(submission.data, vec![("q".to_string(), "hi".to_string())]);
        assert_eq!(events.borrow().last(), Some(&"None".to_string()));
    }

    #[test]
    fn enter_implicitly_submits_a_form_via_its_default_button() {
        let mut dom = Dom::parse(
            "<form id=\"with\" action=\"/one\"><input id=\"q\" name=\"q\"><input name=\"r\"><button id=\"go\" name=\"go\" value=\"1\">Go</button></form>\
             <form id=\"two\" action=\"/two\"><input id=\"a\" name=\"a\"><input name=\"b\"><textarea id=\"ta\" name=\"ta\"></textarea></form>\
             <form id=\"one\" action=\"/three\"><input id=\"only\" name=\"only\"></form>",
        );
        let with = dom.get_element_by_id("with").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let q = dom.get_element_by_id("q").unwrap();
        let two = dom.get_element_by_id("two").unwrap();
        let a = dom.get_element_by_id("a").unwrap();
        let ta = dom.get_element_by_id("ta").unwrap();
        let one = dom.get_element_by_id("one").unwrap();
        let only = dom.get_element_by_id("only").unwrap();

        assert_eq!(dom.default_submit_button(with), Some(go));
        assert_eq!(dom.default_submit_button(two), None);

        let submitted = Rc::new(RefCell::new(Vec::<String>::new()));
        for (label, form) in [("with", with), ("two", two), ("one", one)] {
            let sink = submitted.clone();
            let label = label.to_string();
            dom.add_event_listener(form, "submit", false, move |event, _| {
                sink.borrow_mut().push(format!("{}:{:?}", label, event.submitter));
            });
        }

        dom.key_down(q, "Enter", Modifiers::default());
        dom.key_down(a, "Enter", Modifiers::default());
        dom.key_down(ta, "Enter", Modifiers::default());
        dom.key_down(only, "Enter", Modifiers::default());
        assert_eq!(
            *submitted.borrow(),
            vec![
                format!("with:Some({go})"),
                "one:None".to_string(),
            ],
            "the default button clicks (submitter set); two blocking inputs and a textarea do not auto-submit"
        );

        let blocked = Rc::new(RefCell::new(false));
        let flag = blocked.clone();
        dom.add_event_listener(go, "click", false, move |event, _| {
            *flag.borrow_mut() = true;
            event.prevent_default();
        });
        dom.key_down(q, "Enter", Modifiers::default());
        assert!(*blocked.borrow());
        assert_eq!(submitted.borrow().len(), 2, "a prevented default button blocks the submit");
    }

    #[test]
    fn key_down_activates_buttons_with_enter_and_space() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/go\"><input id=\"q\" name=\"q\" value=\"ab\"><button id=\"go\" type=\"submit\">Go</button><input id=\"reset\" type=\"reset\" value=\"R\"><input id=\"cb\" type=\"checkbox\" name=\"cb\"><input id=\"r1\" type=\"radio\" name=\"r\" value=\"1\"><input id=\"r2\" type=\"radio\" name=\"r\" value=\"2\"><button id=\"plain\" type=\"button\">P</button></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let q = dom.get_element_by_id("q").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let reset = dom.get_element_by_id("reset").unwrap();
        let checkbox = dom.get_element_by_id("cb").unwrap();
        let r1 = dom.get_element_by_id("r1").unwrap();
        let r2 = dom.get_element_by_id("r2").unwrap();
        let submitted = Rc::new(RefCell::new(0usize));
        let sink = submitted.clone();
        dom.add_event_listener(form, "submit", false, move |_, _| {
            *sink.borrow_mut() += 1;
        });

        dom.key_down(go, "Enter", Modifiers::default());
        dom.key_down(go, " ", Modifiers::default());
        assert_eq!(*submitted.borrow(), 2, "Enter and Space activate a submit button");

        dom.key_down(checkbox, " ", Modifiers::default());
        assert!(dom.checked(checkbox));
        dom.key_down(checkbox, "Enter", Modifiers::default());
        assert!(dom.checked(checkbox), "Enter does not toggle a checkbox");
        dom.key_down(checkbox, " ", Modifiers::default());
        assert!(!dom.checked(checkbox));

        dom.key_down(r1, " ", Modifiers::default());
        assert!(dom.checked(r1));
        dom.key_down(r2, " ", Modifiers::default());
        assert!(dom.checked(r2) && !dom.checked(r1));

        dom.set_value(q, "changed");
        dom.key_down(reset, " ", Modifiers::default());
        assert_eq!(dom.value(q), Some("ab".to_string()), "reset button restores defaults");

        dom.key_down(q, " ", Modifiers::default());
        assert_eq!(dom.value(q), Some("ab ".to_string()), "Space still types into text inputs");

        let blocked = Rc::new(RefCell::new(false));
        let flag = blocked.clone();
        dom.add_event_listener(go, "keydown", false, move |event, _| {
            if event.key.as_deref() == Some("Enter") {
                *flag.borrow_mut() = true;
                event.prevent_default();
            }
        });
        dom.key_down(go, "Enter", Modifiers::default());
        assert!(*blocked.borrow());
        assert_eq!(
            *submitted.borrow(),
            2,
            "preventDefault on keydown cancels the activation"
        );
    }

    #[test]
    fn required_radio_group_needs_one_checked_radio() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"r1\" type=\"radio\" name=\"pick\" value=\"1\" required><input id=\"r2\" type=\"radio\" name=\"pick\" value=\"2\"><input id=\"solo\" type=\"radio\" required></form>\
             <form id=\"g\"><input id=\"g1\" type=\"radio\" name=\"pick\" required></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let r1 = dom.get_element_by_id("r1").unwrap();
        let r2 = dom.get_element_by_id("r2").unwrap();
        let solo = dom.get_element_by_id("solo").unwrap();
        let g1 = dom.get_element_by_id("g1").unwrap();

        assert!(dom.validity(r1).unwrap().value_missing);
        assert_eq!(dom.control_validity(r1), Some(false));
        assert!(dom.validate_form(form).contains(&r1));
        assert!(!dom.matches(r1, ":valid"));

        dom.click(r2);
        assert!(dom.checked(r2));
        assert!(
            !dom.validity(r1).unwrap().value_missing,
            "a checked radio satisfies a required radio in the same group"
        );
        assert_eq!(dom.control_validity(r1), Some(true));
        assert!(dom.matches(r1, ":valid"));
        assert!(!dom.validate_form(form).contains(&r1));
        assert!(dom.validate_form(form).contains(&solo), "an unnamed required radio is its own group");
        assert!(dom.validity(g1).unwrap().value_missing, "another form's radio is a different group");
        assert!(!dom.validate_form(dom.get_element_by_id("g").unwrap()).is_empty());

        dom.click(solo);
        dom.set_checked(g1, true);
        assert_eq!(dom.form_validity(form), Some(true));
        assert_eq!(dom.form_validity(dom.get_element_by_id("g").unwrap()), Some(true));
    }

    #[test]
    fn insert_text_respects_maxlength() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"t\" name=\"t\" maxlength=\"3\" value=\"ab\"><textarea id=\"a\" name=\"a\" maxlength=\"2\"></textarea><input id=\"n\" name=\"n\" type=\"number\" maxlength=\"1\" value=\"12\"></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let input = dom.get_element_by_id("t").unwrap();
        let textarea = dom.get_element_by_id("a").unwrap();
        let number = dom.get_element_by_id("n").unwrap();
        let events = Rc::new(RefCell::new(Vec::<String>::new()));
        let before_sink = events.clone();
        dom.add_event_listener(form, "beforeinput", false, move |event, _| {
            before_sink.borrow_mut().push(format!(
                "before:{}",
                event.data.clone().unwrap_or_default()
            ));
        });
        let input_sink = events.clone();
        dom.add_event_listener(form, "input", false, move |event, _| {
            input_sink.borrow_mut().push(format!(
                "input:{}",
                event.detail.clone().unwrap_or_default()
            ));
        });

        assert!(dom.insert_text(input, "XYZ"));
        assert_eq!(dom.value(input), Some("abX".to_string()));
        assert_eq!(dom.selection(input), Some(Selection::caret(3)));
        assert_eq!(
            *events.borrow(),
            vec!["before:X".to_string(), "input:abX".to_string()]
        );
        assert!(!dom.insert_text(input, "Y"), "the value is already at maxlength");
        assert_eq!(events.borrow().len(), 2);

        events.borrow_mut().clear();
        assert!(dom.set_selection(input, 1, 3));
        assert!(dom.insert_text(input, "1234"));
        assert_eq!(dom.value(input), Some("a12".to_string()));
        assert_eq!(dom.selection(input), Some(Selection::caret(3)));
        assert_eq!(
            *events.borrow(),
            vec!["before:12".to_string(), "input:a12".to_string()]
        );

        assert!(dom.insert_text(textarea, "hello"));
        assert_eq!(dom.value(textarea), Some("he".to_string()));

        assert!(dom.insert_text(number, "3"));
        assert_eq!(dom.value(number), Some("123".to_string()), "maxlength does not apply to number");

        assert!(dom.set_value(input, "longer"));
        assert!(dom.validity(input).unwrap().too_long);
        assert_eq!(dom.control_validity(input), Some(false));
    }

    #[test]
    fn select_event_and_set_range_text_edit_without_input_events() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"t\" name=\"t\" value=\"hello world\"><input id=\"ro\" readonly value=\"x\"><div id=\"d\"></div></form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let input = dom.get_element_by_id("t").unwrap();
        let readonly = dom.get_element_by_id("ro").unwrap();
        let div = dom.get_element_by_id("d").unwrap();
        let events = Rc::new(RefCell::new(Vec::<String>::new()));
        for kind in ["select", "input"] {
            let sink = events.clone();
            dom.add_event_listener(form, kind, false, move |event, _| {
                sink.borrow_mut().push(format!(
                    "{}:{:?}:{}:{}:{}",
                    event.kind,
                    event.target,
                    event.detail.clone().unwrap_or_default(),
                    event.bubbles,
                    event.cancelable
                ));
            });
        }

        assert!(dom.select(input));
        assert_eq!(dom.selection(input), Some(Selection::range(0, 11)));
        assert!(!dom.select(input), "already fully selected");
        assert_eq!(
            *events.borrow(),
            vec![format!("select:Some({input}):hello world:true:false")]
        );
        assert!(!dom.select(readonly));
        assert!(!dom.select(div));

        assert!(dom.set_selection(input, 2, 4));
        assert!(dom.select(input), "selecting from a partial range notifies again");
        events.borrow_mut().clear();

        assert!(dom.set_range_text(input, "XYZ", 2, 4));
        assert_eq!(dom.value(input), Some("heXYZo world".to_string()));
        assert_eq!(dom.selection(input), Some(Selection::caret(5)));
        assert!(dom.set_range_text(input, "!", 0, 0));
        assert_eq!(dom.value(input), Some("!heXYZo world".to_string()));
        assert_eq!(dom.selection(input), Some(Selection::caret(1)));
        assert!(events.borrow().is_empty(), "set_range_text is silent");

        assert!(dom.set_range_text(input, "X", 3, 1), "start and end are ordered");
        assert_eq!(dom.value(input), Some("!XXYZo world".to_string()));
        assert_eq!(dom.selection(input), Some(Selection::caret(2)));
        assert!(dom.set_range_text(input, "X", 1, 3));
        assert_eq!(dom.value(input), Some("!XYZo world".to_string()));
        assert!(!dom.set_range_text(input, "X", 1, 2), "same replacement is unchanged");
        assert!(!dom.set_range_text(readonly, "y", 0, 1));
        assert!(!dom.set_range_text(div, "y", 0, 1));
    }

    #[test]
    fn validation_message_and_script_submit_follow_constraints() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/save\" method=\"post\">\
               <input id=\"name\" name=\"n\" required>\
               <input id=\"mail\" name=\"m\" type=\"email\" value=\"bad\">\
             </form>",
        );
        let form = dom.get_element_by_id("f").unwrap();
        let name = dom.get_element_by_id("name").unwrap();
        let mail = dom.get_element_by_id("mail").unwrap();
        assert_eq!(dom.validation_message(name), "Please fill out this field.");
        assert!(dom.validation_message(mail).contains("valid"));

        dom.set_value(name, "Ada");
        dom.set_value(mail, "ada@example.test");
        assert_eq!(dom.validation_message(name), "");
        assert_eq!(dom.validation_message(mail), "");

        dom.set_custom_validity(mail, "that address is taken");
        assert_eq!(dom.validation_message(mail), "that address is taken");
        dom.set_custom_validity(mail, "");
        assert_eq!(dom.validation_message(mail), "");

        // Script submit skips validation and the submit event.
        dom.set_value(name, "");
        assert!(dom.submit_form(form).is_none(), "constrained submit refuses");
        let submission = dom.script_submit_form(form).expect("script submit ignores constraints");
        assert_eq!(submission.action, "/save");
        assert_eq!(submission.method, "post");
        assert!(submission.data.iter().any(|(key, _)| key == "m"));
        assert!(dom.script_submit_form(mail).is_none(), "not a form");
    }

    #[test]
    fn contenteditable_accepts_edits_ime_and_keyboard_input() {
        let mut dom = Dom::parse(
            "<div id=\"ed\" contenteditable=\"true\">hi</div>\
             <div id=\"plain\" contenteditable=\"false\">no</div>\
             <div id=\"outer\" contenteditable><span id=\"inner\">x</span></div>",
        );
        let ed = dom.get_element_by_id("ed").unwrap();
        let plain = dom.get_element_by_id("plain").unwrap();
        let outer = dom.get_element_by_id("outer").unwrap();
        let inner = dom.get_element_by_id("inner").unwrap();
        assert!(dom.is_contenteditable(ed));
        assert!(dom.is_text_editable(ed));
        assert!(dom.is_focusable(ed));
        assert!(!dom.is_contenteditable(plain));
        assert!(dom.is_contenteditable(inner), "contenteditable is inherited");
        assert_eq!(dom.contenteditable_host(inner), Some(outer));
        assert!(!dom.is_text_editable(inner), "edits target the host");
        assert_eq!(dom.value(ed).as_deref(), Some("hi"));

        let seen = Rc::new(RefCell::new(Vec::new()));
        let seen_in = Rc::clone(&seen);
        dom.add_event_listener(ed, "input", false, move |event, _dom| {
            seen_in.borrow_mut().push((
                event.input_type.clone(),
                event.data.clone(),
                event.detail.clone(),
            ));
        });
        assert!(dom.focus(ed));
        assert!(dom.select_all(ed));
        assert!(dom.insert_text(ed, "hello"));
        assert_eq!(dom.text_content(ed), "hello");
        assert_eq!(dom.value(ed).as_deref(), Some("hello"));
        assert_eq!(dom.selection(ed), Some(Selection::caret(5)));
        assert_eq!(
            seen.borrow().last().cloned(),
            Some((
                Some("insertText".to_string()),
                Some("hello".to_string()),
                Some("hello".to_string()),
            ))
        );

        assert!(dom.delete_backward(ed));
        assert_eq!(dom.text_content(ed), "hell");
        dom.key_down(ed, "!", Modifiers::default());
        assert_eq!(dom.text_content(ed), "hell!");
        dom.key_down(ed, "Enter", Modifiers::default());
        assert_eq!(dom.text_content(ed), "hell!\n");
        assert_eq!(
            seen.borrow().last().and_then(|(kind, _, _)| kind.clone()),
            Some("insertLineBreak".to_string())
        );
        assert!(!dom.blur() || dom.commit_value(ed) == false, "no change on blur");

        assert!(dom.composition_start(ed));
        assert!(dom.composition_update(ed, "に"));
        assert!(dom.composition_commit(ed, "に"));
        assert_eq!(dom.text_content(ed), "hell!\nに");
        assert!(dom.set_range_text(ed, "", 0, 1));
        assert_eq!(dom.text_content(ed), "ell!\nに");

        assert!(dom.set_value(outer, "y"));
        assert_eq!(dom.text_content(outer), "y");
        assert!(dom.matches(ed, ":read-write"));
        assert!(dom.matches(plain, ":read-only"));
    }

    #[test]
    fn design_mode_and_exec_command_edit_the_document() {
        let mut dom = Dom::parse("<body><div id=\"a\">hi</div></body>");
        let body = dom.body().unwrap();
        let div = dom.get_element_by_id("a").unwrap();
        assert!(!dom.is_text_editable(body));
        assert!(!dom.is_contenteditable(div));
        dom.set_design_mode(true);
        assert!(dom.is_text_editable(body));
        assert_eq!(dom.contenteditable_host(body), Some(body));
        assert_eq!(dom.contenteditable_host(div), Some(body));
        assert!(dom.focus(body));
        assert!(dom.insert_text(body, "xy"));
        assert_eq!(dom.text_content(body), "hixy");
        assert!(dom.exec_command(body, "selectAll", ""));
        assert_eq!(dom.selection(body), Some(Selection::range(0, 4)));
        assert!(dom.exec_command(body, "insertText", "yo"));
        assert_eq!(dom.text_content(body), "yo");
        assert!(dom.exec_command(body, "insertLineBreak", ""));
        assert_eq!(dom.text_content(body), "yo\n");
        assert!(dom.exec_command(body, "delete", ""));
        assert_eq!(dom.text_content(body), "yo");
        assert!(!dom.exec_command(body, "unknown", ""));
        dom.set_design_mode(false);
        assert!(!dom.is_text_editable(body));

        let input = Dom::parse("<input id=\"i\" value=\"a\">");
        let mut input = input;
        let i = input.get_element_by_id("i").unwrap();
        assert!(input.focus(i));
        assert!(input.exec_command(i, "insertText", "!"));
        assert_eq!(input.value(i).as_deref(), Some("a!"));
    }

    #[test]
    fn form_control_reflection_labels_and_step_up() {
        let mut dom = Dom::parse(
            "<form>\
               <label id=\"lf\" for=\"q\">Q</label>\
               <label id=\"ln\"><input id=\"n\" type=\"number\" name=\"age\" min=\"0\" max=\"10\" step=\"5\" value=\"2\" required></label>\
               <input id=\"q\" name=\"q\" value=\"hi\">\
               <input id=\"c\" type=\"checkbox\" checked>\
             </form>",
        );
        let lf = dom.get_element_by_id("lf").unwrap();
        let ln = dom.get_element_by_id("ln").unwrap();
        let n = dom.get_element_by_id("n").unwrap();
        let q = dom.get_element_by_id("q").unwrap();
        let c = dom.get_element_by_id("c").unwrap();
        assert_eq!(dom.labels(q), vec![lf]);
        assert_eq!(dom.labels(n), vec![ln]);
        assert_eq!(dom.labels(c), vec![]);
        assert_eq!(dom.default_value(q), "hi");
        assert!(dom.set_value(q, "new"));
        assert_eq!(dom.value(q).as_deref(), Some("new"));
        assert_eq!(dom.default_value(q), "hi", "defaultValue ignores edits");
        assert!(dom.default_checked(c));
        assert!(dom.set_checked(c, false));
        assert!(!dom.checked(c));
        assert!(dom.default_checked(c), "defaultChecked keeps the attribute");

        assert!(dom.step_up(n, 1));
        assert_eq!(dom.value(n).as_deref(), Some("5"));
        assert!(dom.step_up(n, 2));
        assert_eq!(dom.value(n).as_deref(), Some("10"), "clamped to max");
        assert!(dom.step_down(n, 1));
        assert_eq!(dom.value(n).as_deref(), Some("5"));
        assert!(!dom.step_up(c, 1), "not a numeric input");

        let range = Dom::parse("<input id=\"r\" type=\"range\" min=\"0\" max=\"100\" method=\"x\" value=\"0\">");
        let mut range = range;
        let r = range.get_element_by_id("r").unwrap();
        assert!(range.step_up(r, 1));
        assert_eq!(range.value(r).as_deref(), Some("1"));
        assert!(!range.step_down(r, 1) || range.value(r).as_deref() == Some("0"));
    }

    #[test]
    fn right_and_middle_clicks_dispatch_contextmenu_and_auxclick() {
        let mut dom = Dom::parse("<div id=\"a\"></div>");
        let a = dom.get_element_by_id("a").unwrap();
        let seen = Rc::new(RefCell::new(Vec::new()));
        let s1 = seen.clone();
        dom.add_event_listener(a, "contextmenu", false, move |event, _| {
            s1.borrow_mut()
                .push(format!("context:{}:{}:{}", event.button, event.client_x, event.client_y));
        });
        let s2 = seen.clone();
        dom.add_event_listener(a, "auxclick", false, move |event, _| {
            s2.borrow_mut()
                .push(format!("aux:{}:{}:{}", event.button, event.client_x, event.client_y));
        });
        dom.click_at(a, 4, 5, 2);
        dom.click_at(a, 6, 7, 1);
        dom.click_at(a, 8, 9, 0);
        assert_eq!(seen.borrow().as_slice(), ["context:2:4:5", "aux:1:6:7"]);
    }
}

#[cfg(test)]
mod host_input_tests {
    use super::*;
    use crate::css::StyleSheet;
    use crate::layout::layout_element_boxes;
    use jawn_ui::{InputEvent, Key, Modifiers as HostModifiers, PointerButton};

    #[test]
    fn host_input_clicks_focuses_types_and_composes() {
        let document = jawn_web_text::html::parse("<input id=\"name\" style=\"width: 40px; height: 12px;\">");
        let sheet = StyleSheet::parse("");
        let boxes = layout_element_boxes(&document, &sheet, 100, 30);
        let input_box = boxes.iter().max_by_key(|b| b.path.len()).expect("input box");
        let (px, py) = (input_box.x + input_box.width / 2, input_box.y + input_box.height / 2);
        let mut dom = Dom::parse("<input id=\"name\" style=\"width: 40px; height: 12px;\">");
        let input = dom.get_element_by_id("name").expect("input");
        let click = InputEvent::PointerButton {
            x: px,
            y: py,
            button: PointerButton::Left,
            pressed: true,
        };
        assert!(dom.handle_input(&boxes, &click));
        assert_eq!(dom.active_element(), Some(input));
        assert!(dom.handle_input(&boxes, &InputEvent::Text { text: "hi".into() }));
        assert_eq!(dom.value(input).as_deref(), Some("hi"));
        assert!(dom.handle_input(
            &boxes,
            &InputEvent::Key {
                key: Key::Backspace,
                pressed: true,
                modifiers: HostModifiers::default(),
            }
        ));
        assert_eq!(dom.value(input).as_deref(), Some("h"));
        assert!(dom.handle_input(&boxes, &InputEvent::Preedit { text: "に".into() }));
        assert_eq!(dom.composition_text(input).as_deref(), Some("に"));
        assert!(dom.handle_input(&boxes, &InputEvent::Text { text: "日本".into() }));
        assert!(dom.composition_text(input).is_none());
        assert!(dom.value(input).unwrap().contains("日本"));
        dom.set_value(input, "hello");
        let right = input_box.x + input_box.width - 1;
        let left = input_box.x + 1;
        assert!(dom.handle_input(
            &boxes,
            &InputEvent::PointerButton {
                x: right,
                y: py,
                button: PointerButton::Left,
                pressed: true,
            }
        ));
        assert!(dom.handle_input(&boxes, &InputEvent::PointerMove { x: left, y: py }));
        let selection = dom.selection(input).expect("selection");
        assert!(selection.start < selection.end, "drag selects text");
        assert!(dom.handle_input(
            &boxes,
            &InputEvent::PointerButton {
                x: left,
                y: py,
                button: PointerButton::Left,
                pressed: false,
            }
        ));
        assert!(dom.handle_input(&boxes, &InputEvent::Focus { focused: false }));
        assert_eq!(dom.active_element(), None);
    }

    #[test]
    fn pointer_events_none_overlay_passes_through_hit_test() {
        let html = "<button id=\"b\" style=\"position:absolute;left:0;top:0;width:100px;height:100px;\">Go</button>\
<div id=\"overlay\" class=\"off\" style=\"position:absolute;left:0;top:0;width:100px;height:100px;\"></div>";
        let document = jawn_web_text::html::parse(html);
        let sheet = StyleSheet::parse(".off { pointer-events: none; }");
        let boxes = layout_element_boxes(&document, &sheet, 200, 200);
        let dom = Dom::parse(html);
        let button = dom.get_element_by_id("b").expect("button");
        let overlay = dom.get_element_by_id("overlay").expect("overlay");

        let overlay_box = boxes
            .iter()
            .find(|b| dom.element_at_path(&b.path) == Some(overlay))
            .expect("overlay box");
        assert!(!overlay_box.pointer_events);
        let button_box = boxes
            .iter()
            .find(|b| dom.element_at_path(&b.path) == Some(button))
            .expect("button box");
        assert!(button_box.pointer_events);

        assert_eq!(dom.element_at_point(&boxes, 50, 50), Some(button));
    }

    #[test]
    fn pointer_axis_dispatches_wheel_to_the_hit_element() {
        let html = "<div id='list' style='position:absolute;left:0;top:0;width:200px;height:200px;'><div id='apps' style='position:absolute;left:0;top:0;width:120px;height:120px;'>apps</div></div>";
        let document = jawn_web_text::html::parse(html);
        let sheet = StyleSheet::parse("");
        let boxes = layout_element_boxes(&document, &sheet, 200, 200);
        let mut dom = Dom::parse(html);
        let list = dom.get_element_by_id("list").expect("list");

        let seen = std::rc::Rc::new(std::cell::RefCell::new(Vec::<(i32, i32)>::new()));
        let sink = seen.clone();
        dom.add_event_listener(list, "wheel", false, move |event, _| {
            sink.borrow_mut().push((event.delta_x, event.delta_y));
        });

        let handled = dom.handle_input(
            &boxes,
            &InputEvent::PointerAxis { x: 50, y: 50, dx: 0, dy: -120 },
        );
        assert!(handled, "wheel over a hit element is handled");
        let borrowed = seen.borrow();
        assert_eq!(borrowed.len(), 1, "one wheel event fired");
        assert_eq!(borrowed[0], (0, -120), "wheel deltas reach the listener");
    }
}
