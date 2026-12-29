//! DOM event dispatch for `jawn-web` (A2).
//!
//! Listeners attach to a [`NodeId`] for an event kind and a capture flag.
//! Dispatch walks the ancestor chain: capture from the root down to the target,
//! the target itself, then bubbling back up while the event bubbles. Listeners
//! can call [`Event::prevent_default`], [`Event::stop_propagation`] and
//! [`Event::stop_immediate_propagation`], inspect the event path and mutate the
//! DOM while running. Callbacks share a cell with the listener store so a
//! listener can be removed mid-dispatch and a listener can dispatch another
//! event re-entrantly. Events carry keyboard, input, mouse/pointer and wheel
//! payload fields.

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::dom::{Dom, NodeId};
use crate::runtime::{JsError, JsRuntime, JsValue};

/// A handle returned by [`Dom::add_event_listener`].
pub type ListenerId = u64;

/// A listener callback: the event being dispatched and the live DOM.
pub type ListenerCallback = Box<dyn FnMut(&mut Event, &mut Dom)>;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventPhase {
    Capture,
    Target,
    Bubbling,
}

/// Keyboard modifier state for a key event.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Modifiers {
    pub shift: bool,
    pub ctrl: bool,
    pub alt: bool,
    pub meta: bool,
}

impl Modifiers {
    pub fn new() -> Modifiers {
        Modifiers::default()
    }

    pub fn shift(mut self) -> Modifiers {
        self.shift = true;
        self
    }

    pub fn ctrl(mut self) -> Modifiers {
        self.ctrl = true;
        self
    }

    pub fn alt(mut self) -> Modifiers {
        self.alt = true;
        self
    }

    pub fn meta(mut self) -> Modifiers {
        self.meta = true;
        self
    }
}

/// An active pointer capture: the element receiving the pointer's events until
/// release, plus the pointer identity captured with it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PointerCapture {
    pub node: NodeId,
    pub pointer_type: String,
    pub primary: bool,
}

/// One event crossing the DOM.
#[derive(Clone, Debug, PartialEq)]
pub struct Event {
    pub kind: String,
    pub target: Option<NodeId>,
    pub current_target: Option<NodeId>,
    pub phase: EventPhase,
    pub bubbles: bool,
    pub cancelable: bool,
    pub default_prevented: bool,
    pub propagation_stopped: bool,
    pub immediate_stopped: bool,
    /// The DOM `cancelBubble` flag; setting it stops further propagation.
    pub cancel_bubble: bool,
    /// The other node involved in the event (`focusout`'s new target, ...).
    pub related_target: Option<NodeId>,
    /// The dispatch path: target, parent, ..., document root.
    pub path: Vec<NodeId>,
    /// Free-form payload for host events (`input` value, key name, ...).
    pub detail: Option<String>,
    /// Keyboard key name for `keydown`/`keyup` events.
    pub key: Option<String>,
    /// Keyboard modifiers for key events.
    pub modifiers: Modifiers,
    /// `InputEvent.inputType` for `beforeinput`/`input` events.
    pub input_type: Option<String>,
    /// `InputEvent.data` (inserted/deleted text) for input events.
    pub data: Option<String>,
    /// Mouse/pointer button that changed (`-1` when none).
    pub button: i16,
    /// Bitmask of currently pressed buttons.
    pub buttons: u16,
    /// Viewport-relative pointer coordinates (`clientX`/`clientY`).
    pub client_x: i32,
    pub client_y: i32,
    /// Screen-relative pointer coordinates (`screenX`/`screenY`).
    pub screen_x: i32,
    pub screen_y: i32,
    /// Wheel deltas (`WheelEvent.deltaX`/`deltaY`).
    pub delta_x: i32,
    pub delta_y: i32,
    /// Pointer identifier (`PointerEvent.pointerId`).
    pub pointer_id: Option<u32>,
    /// Pointer kind (`mouse`, `touch`, `pen`).
    pub pointer_type: Option<String>,
    /// Whether this pointer is the primary pointer.
    pub is_primary: Option<bool>,
    /// The submit button that triggered a `submit` event (`SubmitEvent.submitter`).
    pub submitter: Option<NodeId>,
    /// The `DataTransfer` carried by drag-and-drop events.
    pub data_transfer: Option<DataTransfer>,
    /// `Event.timeStamp` in milliseconds.
    pub time_stamp: f64,
    /// `Event.isTrusted`: true for engine/host-originated events.
    pub is_trusted: bool,
}

impl Event {
    pub fn new(kind: &str) -> Event {
        Event {
            kind: kind.to_string(),
            target: None,
            current_target: None,
            phase: EventPhase::Target,
            bubbles: true,
            cancelable: true,
            default_prevented: false,
            propagation_stopped: false,
            immediate_stopped: false,
            cancel_bubble: false,
            related_target: None,
            path: Vec::new(),
            detail: None,
            key: None,
            modifiers: Modifiers::default(),
            input_type: None,
            data: None,
            button: -1,
            buttons: 0,
            client_x: 0,
            client_y: 0,
            screen_x: 0,
            screen_y: 0,
            delta_x: 0,
            delta_y: 0,
            pointer_id: None,
            pointer_type: None,
            is_primary: None,
            submitter: None,
            data_transfer: None,
            time_stamp: 0.0,
            is_trusted: false,
        }
    }

    pub fn with_bubbles(mut self, bubbles: bool) -> Event {
        self.bubbles = bubbles;
        self
    }

    pub fn with_cancelable(mut self, cancelable: bool) -> Event {
        self.cancelable = cancelable;
        self
    }

    pub fn with_detail(mut self, detail: impl Into<String>) -> Event {
        self.detail = Some(detail.into());
        self
    }

    pub fn with_related_target(mut self, node: NodeId) -> Event {
        self.related_target = Some(node);
        self
    }

    pub fn with_key(mut self, key: impl Into<String>) -> Event {
        self.key = Some(key.into());
        self
    }

    pub fn with_modifiers(mut self, modifiers: Modifiers) -> Event {
        self.modifiers = modifiers;
        self
    }

    pub fn with_input_type(mut self, input_type: impl Into<String>) -> Event {
        self.input_type = Some(input_type.into());
        self
    }

    pub fn with_data(mut self, data: impl Into<String>) -> Event {
        self.data = Some(data.into());
        self
    }

    pub fn with_button(mut self, button: i16) -> Event {
        self.button = button;
        self
    }

    pub fn with_buttons(mut self, buttons: u16) -> Event {
        self.buttons = buttons;
        self
    }

    pub fn with_client(mut self, x: i32, y: i32) -> Event {
        self.client_x = x;
        self.client_y = y;
        self
    }

    pub fn with_screen(mut self, x: i32, y: i32) -> Event {
        self.screen_x = x;
        self.screen_y = y;
        self
    }

    pub fn with_delta(mut self, x: i32, y: i32) -> Event {
        self.delta_x = x;
        self.delta_y = y;
        self
    }

    pub fn with_pointer(mut self, id: u32, kind: &str, primary: bool) -> Event {
        self.pointer_id = Some(id);
        self.pointer_type = Some(kind.to_string());
        self.is_primary = Some(primary);
        self
    }

    pub fn with_submitter(mut self, submitter: NodeId) -> Event {
        self.submitter = Some(submitter);
        self
    }

    pub fn with_time_stamp(mut self, time_stamp: f64) -> Event {
        self.time_stamp = time_stamp;
        self
    }

    pub fn with_is_trusted(mut self, is_trusted: bool) -> Event {
        self.is_trusted = is_trusted;
        self
    }

    pub fn with_data_transfer(mut self, data_transfer: DataTransfer) -> Event {
        self.data_transfer = Some(data_transfer);
        self
    }

    pub fn prevent_default(&mut self) {
        if self.cancelable {
            self.default_prevented = true;
        }
    }

    /// Stop propagation to the next node; remaining listeners on the current
    /// target still run. Sets the DOM `cancelBubble` flag too.
    pub fn stop_propagation(&mut self) {
        self.propagation_stopped = true;
        self.cancel_bubble = true;
    }

    /// Stop dispatch immediately, including other listeners on the same target.
    pub fn stop_immediate_propagation(&mut self) {
        self.propagation_stopped = true;
        self.immediate_stopped = true;
        self.cancel_bubble = true;
    }

    /// The `cancelBubble = true` shorthand for [`Event::stop_propagation`].
    pub fn cancel_bubble(&mut self) {
        self.stop_propagation();
    }

    /// The dispatch path (target to root) captured when dispatch started.
    pub fn composed_path(&self) -> &[NodeId] {
        &self.path
    }
}

/// The `DataTransfer` payload carried by drag-and-drop events: ordered
/// `(format, value)` entries, attached file names and the effect strings.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DataTransfer {
    data: Vec<(String, String)>,
    pub files: Vec<String>,
    pub effect_allowed: String,
    pub drop_effect: String,
}

impl Default for DataTransfer {
    fn default() -> DataTransfer {
        DataTransfer {
            data: Vec::new(),
            files: Vec::new(),
            effect_allowed: "uninitialized".to_string(),
            drop_effect: "none".to_string(),
        }
    }
}

impl DataTransfer {
    pub fn new() -> DataTransfer {
        DataTransfer::default()
    }

    /// `setData(format, value)`: formats are case-insensitive and empty
    /// formats are ignored; setting an existing format replaces its value.
    pub fn set_data(&mut self, format: &str, value: &str) {
        let key = format.trim().to_ascii_lowercase();
        if key.is_empty() {
            return;
        }
        if let Some(entry) = self.data.iter_mut().find(|(name, _)| *name == key) {
            entry.1 = value.to_string();
        } else {
            self.data.push((key, value.to_string()));
        }
    }

    /// `getData(format)`: the stored value, or an empty string.
    pub fn get_data(&self, format: &str) -> String {
        let key = format.trim().to_ascii_lowercase();
        self.data
            .iter()
            .find(|(name, _)| *name == key)
            .map_or_else(String::new, |(_, value)| value.clone())
    }

    /// `clearData(format?)`: remove one format, or every format when `None`.
    pub fn clear_data(&mut self, format: Option<&str>) {
        match format {
            Some(format) => {
                let key = format.trim().to_ascii_lowercase();
                self.data.retain(|(name, _)| *name != key);
            }
            None => self.data.clear(),
        }
    }

    /// `types`: the stored formats in insertion order, plus `files` when any
    /// files are attached.
    pub fn types(&self) -> Vec<String> {
        let mut types: Vec<String> = self.data.iter().map(|(name, _)| name.clone()).collect();
        if !self.files.is_empty() && !types.iter().any(|name| name == "files") {
            types.push("files".to_string());
        }
        types
    }

    /// The stored `(format, value)` pairs in insertion order.
    pub fn items(&self) -> &[(String, String)] {
        &self.data
    }

    pub fn is_empty(&self) -> bool {
        self.data.is_empty() && self.files.is_empty()
    }

    pub fn add_file(&mut self, name: &str) {
        self.files.push(name.to_string());
    }
}

/// Drag-and-drop state machine over the live DOM. `start` dispatches
/// `dragstart` with the payload; `enter`/`over` let a target accept the drag by
/// calling `preventDefault()`, which marks it as the drop target; `drop`
/// delivers the payload to that target; `end` dispatches `dragend` on the
/// source and closes the session.
#[derive(Clone, Debug)]
pub struct DragSession {
    data: DataTransfer,
    source: Option<NodeId>,
    target: Option<NodeId>,
    accepted: bool,
    active: bool,
}

impl Default for DragSession {
    fn default() -> DragSession {
        DragSession::new()
    }
}

impl DragSession {
    pub fn new() -> DragSession {
        DragSession {
            data: DataTransfer::new(),
            source: None,
            target: None,
            accepted: false,
            active: false,
        }
    }

    /// Begin a drag from `source` with `data`; false when a `dragstart`
    /// listener cancelled it.
    pub fn start(&mut self, dom: &mut Dom, source: NodeId, data: DataTransfer) -> bool {
        self.data = data;
        self.source = Some(source);
        self.target = None;
        self.accepted = false;
        self.active = true;
        let event = dom.dispatch_event(
            source,
            Event::new("dragstart").with_data_transfer(self.data.clone()),
        );
        if event.default_prevented {
            self.active = false;
            return false;
        }
        true
    }

    pub fn data(&self) -> &DataTransfer {
        &self.data
    }

    pub fn data_mut(&mut self) -> &mut DataTransfer {
        &mut self.data
    }

    pub fn source(&self) -> Option<NodeId> {
        self.source
    }

    pub fn target(&self) -> Option<NodeId> {
        self.target
    }

    pub fn is_active(&self) -> bool {
        self.active
    }

    /// `dragenter` over `target`; prevented means the target accepts the drag.
    pub fn enter(&mut self, dom: &mut Dom, target: NodeId, x: i32, y: i32) -> bool {
        if !self.active {
            return false;
        }
        let event = dom.dispatch_event(
            target,
            Event::new("dragenter")
                .with_client(x, y)
                .with_data_transfer(self.data.clone()),
        );
        self.accepted = event.default_prevented;
        if self.accepted {
            self.target = Some(target);
        }
        self.accepted
    }

    /// `dragover` over `target`; prevented means the target accepts a drop.
    pub fn over(&mut self, dom: &mut Dom, target: NodeId, x: i32, y: i32) -> bool {
        if !self.active {
            return false;
        }
        let event = dom.dispatch_event(
            target,
            Event::new("dragover")
                .with_client(x, y)
                .with_data_transfer(self.data.clone()),
        );
        self.accepted = event.default_prevented;
        if self.accepted {
            self.target = Some(target);
        }
        self.accepted
    }

    /// `drop` on `target`; delivers the payload when the last enter/over
    /// accepted it for that target.
    pub fn drop(&mut self, dom: &mut Dom, target: NodeId, x: i32, y: i32) -> Option<DataTransfer> {
        if !self.active || !self.accepted || self.target != Some(target) {
            return None;
        }
        dom.dispatch_event(
            target,
            Event::new("drop")
                .with_client(x, y)
                .with_data_transfer(self.data.clone()),
        );
        Some(self.data.clone())
    }

    /// Dispatch `dragend` on the source and finish the drag.
    pub fn end(&mut self, dom: &mut Dom) {
        if let Some(source) = self.source {
            dom.dispatch_event(
                source,
                Event::new("dragend").with_data_transfer(self.data.clone()),
            );
        }
        self.active = false;
        self.accepted = false;
        self.target = None;
    }

    /// A shared hub holding this session's current payload.
    pub fn hub(&self) -> DragHub {
        DragHub::with_data(self.data.clone())
    }
}

/// Shared drag-and-drop state exposed to page script through the
/// `__jawn_drag_*` host functions and `DRAG_DROP_SHIM_JS`.
#[derive(Clone, Debug)]
pub struct DragHub {
    inner: Arc<Mutex<DataTransfer>>,
}

impl Default for DragHub {
    fn default() -> DragHub {
        DragHub::new()
    }
}

impl DragHub {
    pub fn new() -> DragHub {
        DragHub {
            inner: Arc::new(Mutex::new(DataTransfer::new())),
        }
    }

    pub fn with_data(data: DataTransfer) -> DragHub {
        DragHub {
            inner: Arc::new(Mutex::new(data)),
        }
    }

    fn lock(&self) -> MutexGuard<'_, DataTransfer> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn snapshot(&self) -> DataTransfer {
        self.lock().clone()
    }

    pub fn replace(&self, data: DataTransfer) {
        *self.lock() = data;
    }

    pub fn set_data(&self, format: &str, value: &str) {
        self.lock().set_data(format, value);
    }

    pub fn get_data(&self, format: &str) -> String {
        self.lock().get_data(format)
    }

    pub fn clear_data(&self, format: Option<&str>) {
        self.lock().clear_data(format);
    }

    pub fn types(&self) -> Vec<String> {
        self.lock().types()
    }

    pub fn files(&self) -> Vec<String> {
        self.lock().files.clone()
    }

    pub fn add_file(&self, name: &str) {
        self.lock().add_file(name);
    }

    pub fn set_effect_allowed(&self, effect: &str) {
        self.lock().effect_allowed = effect.to_string();
    }

    pub fn effect_allowed(&self) -> String {
        self.lock().effect_allowed.clone()
    }

    pub fn set_drop_effect(&self, effect: &str) {
        self.lock().drop_effect = effect.to_string();
    }

    pub fn drop_effect(&self) -> String {
        self.lock().drop_effect.clone()
    }

    pub fn reset(&self) {
        *self.lock() = DataTransfer::new();
    }

    /// Register the `__jawn_drag_*` host functions and evaluate
    /// `DRAG_DROP_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_drag_set_data",
            Box::new(move |args| {
                let format = drag_string_arg(args.first(), "drag format")?;
                let value = drag_string_arg(args.get(1), "drag value")?;
                hub.set_data(&format, &value);
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_drag_get_data",
            Box::new(move |args| {
                let format = drag_string_arg(args.first(), "drag format")?;
                Ok(JsValue::String(hub.get_data(&format)))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_drag_clear_data",
            Box::new(move |args| {
                let format = match args.first() {
                    None | Some(JsValue::Null) | Some(JsValue::Undefined) => None,
                    Some(JsValue::String(text)) => Some(text.clone()),
                    _ => return Err(JsError::new("drag format must be a string or null")),
                };
                hub.clear_data(format.as_deref());
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_drag_types",
            Box::new(move |_args| {
                let items: Vec<String> = hub
                    .types()
                    .iter()
                    .map(|name| drag_json_quote(name))
                    .collect();
                Ok(JsValue::String(format!("[{}]", items.join(","))))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_drag_files",
            Box::new(move |_args| {
                let items: Vec<String> = hub
                    .files()
                    .iter()
                    .map(|name| drag_json_quote(name))
                    .collect();
                Ok(JsValue::String(format!("[{}]", items.join(","))))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_drag_add_file",
            Box::new(move |args| {
                let name = drag_string_arg(args.first(), "drag file name")?;
                hub.add_file(&name);
                Ok(JsValue::Undefined)
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_drag_effect_allowed",
            Box::new(move |args| {
                if let Some(effect) = args.first().and_then(JsValue::as_str) {
                    hub.set_effect_allowed(effect);
                }
                Ok(JsValue::String(hub.effect_allowed()))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_drag_drop_effect",
            Box::new(move |args| {
                if let Some(effect) = args.first().and_then(JsValue::as_str) {
                    hub.set_drop_effect(effect);
                }
                Ok(JsValue::String(hub.drop_effect()))
            }),
        )?;
        let hub = self.clone();
        runtime.define_host_function(
            "__jawn_drag_reset",
            Box::new(move |_args| {
                hub.reset();
                Ok(JsValue::Undefined)
            }),
        )?;
        runtime.eval(DRAG_DROP_SHIM_JS)?;
        Ok(())
    }
}

fn drag_string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    match value {
        Some(JsValue::String(text)) => Ok(text.clone()),
        Some(JsValue::Number(number)) => Ok(number.to_string()),
        _ => Err(JsError::new(format!("{what} must be a string"))),
    }
}

fn drag_json_quote(text: &str) -> String {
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

/// JavaScript shim installing `DataTransfer`, `DragEvent` and the
/// `jawnosDrag` helper over the `__jawn_drag_*` host functions.
pub const DRAG_DROP_SHIM_JS: &str = r#"
(function () {
  function DataTransfer() {
    this._effectAllowed = 'uninitialized';
    this._dropEffect = 'none';
  }
  DataTransfer.prototype.setData = function (format, value) {
    __jawn_drag_set_data(String(format), String(value));
  };
  DataTransfer.prototype.getData = function (format) {
    return String(__jawn_drag_get_data(String(format)));
  };
  DataTransfer.prototype.clearData = function (format) {
    if (format === undefined || format === null) __jawn_drag_clear_data(null);
    else __jawn_drag_clear_data(String(format));
  };
  Object.defineProperty(DataTransfer.prototype, 'types', {
    get: function () { return JSON.parse(String(__jawn_drag_types())); }
  });
  Object.defineProperty(DataTransfer.prototype, 'files', {
    get: function () { return JSON.parse(String(__jawn_drag_files())); }
  });
  Object.defineProperty(DataTransfer.prototype, 'effectAllowed', {
    get: function () { return String(__jawn_drag_effect_allowed()); },
    set: function (value) { __jawn_drag_effect_allowed(String(value)); }
  });
  Object.defineProperty(DataTransfer.prototype, 'dropEffect', {
    get: function () { return String(__jawn_drag_drop_effect()); },
    set: function (value) { __jawn_drag_drop_effect(String(value)); }
  });
  DataTransfer.prototype.addFile = function (name) { __jawn_drag_add_file(String(name)); };

  function DragEvent(type, init) {
    init = init || {};
    this.type = String(type);
    this.bubbles = !!init.bubbles;
    this.cancelable = !!init.cancelable;
    this.clientX = Number(init.clientX || 0);
    this.clientY = Number(init.clientY || 0);
    this.dataTransfer = init.dataTransfer || new DataTransfer();
    this.defaultPrevented = false;
  }
  DragEvent.prototype.preventDefault = function () { if (this.cancelable) this.defaultPrevented = true; };
  DragEvent.prototype.stopPropagation = function () {};

  globalThis.DataTransfer = DataTransfer;
  globalThis.DragEvent = DragEvent;
  globalThis.jawnosDrag = {
    dataTransfer: function () { return new DataTransfer(); },
    event: function (type, init) { return new DragEvent(type, init); },
    reset: function () { __jawn_drag_reset(); },
    setData: function (format, value) { __jawn_drag_set_data(String(format), String(value)); },
    getData: function (format) { return String(__jawn_drag_get_data(String(format))); },
    types: function () { return JSON.parse(String(__jawn_drag_types())); },
    files: function () { return JSON.parse(String(__jawn_drag_files())); },
    clearData: function (format) {
      if (format === undefined || format === null) __jawn_drag_clear_data(null);
      else __jawn_drag_clear_data(String(format));
    }
  };
})();
"#;

/// One registered event listener.
pub struct Listener {
    pub(crate) node: NodeId,
    pub(crate) kind: String,
    pub(crate) capture: bool,
    pub(crate) once: bool,
    pub(crate) callback: Rc<RefCell<ListenerCallback>>,
}

type SnapshotEntry = (ListenerId, NodeId, bool, bool, Rc<RefCell<ListenerCallback>>);

impl Dom {
    /// Register a listener on `node` for `kind` (case-insensitive).
    pub fn add_event_listener<F>(
        &mut self,
        node: NodeId,
        kind: &str,
        capture: bool,
        callback: F,
    ) -> ListenerId
    where
        F: FnMut(&mut Event, &mut Dom) + 'static,
    {
        self.add_listener_with_options(node, kind, capture, false, callback)
    }

    /// Register a listener with explicit `capture` and `once` options.
    pub fn add_listener_with_options<F>(
        &mut self,
        node: NodeId,
        kind: &str,
        capture: bool,
        once: bool,
        callback: F,
    ) -> ListenerId
    where
        F: FnMut(&mut Event, &mut Dom) + 'static,
    {
        let id = self.next_listener_id;
        self.next_listener_id += 1;
        let callback: ListenerCallback = Box::new(callback);
        self.listeners.insert(
            id,
            Listener {
                node,
                kind: kind.to_ascii_lowercase(),
                capture,
                once,
                callback: Rc::new(RefCell::new(callback)),
            },
        );
        id
    }

    /// Register a listener that removes itself before running once.
    pub fn add_once_listener<F>(
        &mut self,
        node: NodeId,
        kind: &str,
        capture: bool,
        callback: F,
    ) -> ListenerId
    where
        F: FnMut(&mut Event, &mut Dom) + 'static,
    {
        self.add_listener_with_options(node, kind, capture, true, callback)
    }

    pub fn remove_event_listener(&mut self, id: ListenerId) {
        self.listeners.remove(&id);
    }

    pub fn listener_count(&self) -> usize {
        self.listeners.len()
    }

    /// Dispatch an event at `target`, returning it with `default_prevented`
    /// and propagation flags set by the listeners that ran.
    pub fn dispatch_event(&mut self, target: NodeId, mut event: Event) -> Event {
        if target >= self.nodes.len() {
            return event;
        }
        event.kind = event.kind.to_ascii_lowercase();
        event.target = Some(target);
        event.default_prevented = false;
        event.propagation_stopped = false;
        event.immediate_stopped = false;
        event.cancel_bubble = false;

        // The path is target, parent, ..., document root.
        let mut path = vec![target];
        let mut current = self.parent(target);
        while let Some(parent) = current {
            path.push(parent);
            current = self.parent(parent);
        }
        event.path = path.clone();

        // Snapshot the matching listeners; the store stays live on the Dom so
        // callbacks can add/remove listeners and dispatch re-entrantly.
        let snapshot: Vec<SnapshotEntry> = {
            let mut entries: Vec<SnapshotEntry> = self
                .listeners
                .iter()
                .filter(|(_, listener)| listener.kind.eq_ignore_ascii_case(&event.kind))
                .map(|(id, listener)| {
                    (
                        *id,
                        listener.node,
                        listener.capture,
                        listener.once,
                        Rc::clone(&listener.callback),
                    )
                })
                .collect();
            entries.sort_by_key(|entry| entry.0);
            entries
        };

        // Capture: root down to (but not including) the target.
        let mut reached_target = true;
        for &node in path.iter().skip(1).rev() {
            if event.propagation_stopped {
                reached_target = false;
                break;
            }
            self.invoke_listeners(&snapshot, &mut event, node, EventPhase::Capture, true);
        }
        // Target: capture listeners first, then bubble listeners.
        if reached_target && !event.immediate_stopped {
            self.invoke_listeners(&snapshot, &mut event, target, EventPhase::Target, true);
        }
        if reached_target && !event.immediate_stopped {
            self.invoke_listeners(&snapshot, &mut event, target, EventPhase::Target, false);
        }
        // Bubble: parent up to root.
        if event.bubbles && !event.propagation_stopped {
            for &node in path.iter().skip(1) {
                if event.propagation_stopped {
                    break;
                }
                self.invoke_listeners(&snapshot, &mut event, node, EventPhase::Bubbling, false);
            }
        }

        event.current_target = None;
        if let Some(trace) = &mut self.event_trace {
            trace.push((target, event.clone()));
        }
        event
    }

    /// Dispatch a bubbling, cancelable `mouseover` at `(client_x, client_y)`
    /// with `related` as `related_target`.
    pub fn mouse_over(
        &mut self,
        node: NodeId,
        related: Option<NodeId>,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.mouse_move_event(node, "mouseover", true, true, related, client_x, client_y)
    }

    /// Dispatch a bubbling, cancelable `mouseout`.
    pub fn mouse_out(
        &mut self,
        node: NodeId,
        related: Option<NodeId>,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.mouse_move_event(node, "mouseout", true, true, related, client_x, client_y)
    }

    /// Dispatch a non-bubbling, non-cancelable `mouseenter`.
    pub fn mouse_enter(
        &mut self,
        node: NodeId,
        related: Option<NodeId>,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.mouse_move_event(node, "mouseenter", false, false, related, client_x, client_y)
    }

    /// Dispatch a non-bubbling, non-cancelable `mouseleave`.
    pub fn mouse_leave(
        &mut self,
        node: NodeId,
        related: Option<NodeId>,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.mouse_move_event(node, "mouseleave", false, false, related, client_x, client_y)
    }

    /// Dispatch a bubbling, cancelable `dblclick` at `(client_x, client_y)`
    /// with `button` and its buttons bitmask.
    pub fn double_click(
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
        let event = Event::new("dblclick")
            .with_bubbles(true)
            .with_cancelable(true)
            .with_client(client_x, client_y)
            .with_button(button)
            .with_buttons(buttons);
        self.dispatch_event(node, event)
    }

    /// Capture `pointer_id` to `node`; returns false if the pointer is already
    /// captured by another node. Dispatches a bubbling, non-cancelable
    /// `gotpointercapture` on the capturing node.
    pub fn set_pointer_capture_as(
        &mut self,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
    ) -> bool {
        if node >= self.len() {
            return false;
        }
        if let Some(existing) = self.pointer_captures.get(&pointer_id) {
            return existing.node == node;
        }
        let capture = PointerCapture {
            node,
            pointer_type: pointer_type.to_string(),
            primary,
        };
        self.pointer_captures.insert(pointer_id, capture.clone());
        self.dispatch_pointer_capture("gotpointercapture", &capture, pointer_id);
        true
    }

    /// Capture `pointer_id` to `node` as the primary mouse pointer.
    pub fn set_pointer_capture(&mut self, node: NodeId, pointer_id: u32) -> bool {
        self.set_pointer_capture_as(node, pointer_id, "mouse", true)
    }

    /// Release `pointer_id` only when `node` owns the capture; dispatches a
    /// bubbling, non-cancelable `lostpointercapture` on `node`.
    pub fn release_pointer_capture(&mut self, node: NodeId, pointer_id: u32) -> bool {
        let owned = self
            .pointer_captures
            .get(&pointer_id)
            .map_or(false, |capture| capture.node == node);
        if !owned {
            return false;
        }
        if let Some(capture) = self.pointer_captures.remove(&pointer_id) {
            self.dispatch_pointer_capture("lostpointercapture", &capture, pointer_id);
        }
        true
    }

    /// True when `node` owns the capture for `pointer_id`.
    pub fn has_pointer_capture(&self, node: NodeId, pointer_id: u32) -> bool {
        self.pointer_captures
            .get(&pointer_id)
            .map_or(false, |capture| capture.node == node)
    }

    /// The node currently capturing `pointer_id`.
    pub fn pointer_capture(&self, pointer_id: u32) -> Option<NodeId> {
        self.pointer_captures
            .get(&pointer_id)
            .map(|capture| capture.node)
    }

    fn dispatch_pointer_capture(&mut self, kind: &str, capture: &PointerCapture, pointer_id: u32) {
        let event = Event::new(kind)
            .with_bubbles(true)
            .with_cancelable(false)
            .with_pointer(pointer_id, &capture.pointer_type, capture.primary);
        self.dispatch_event(capture.node, event);
    }

    fn implicit_release_pointer_capture(&mut self, pointer_id: u32) {
        if let Some(capture) = self.pointer_captures.remove(&pointer_id) {
            self.dispatch_pointer_capture("lostpointercapture", &capture, pointer_id);
        }
    }

    /// Dispatch a bubbling, cancelable pointer event with pointer identity/type,
    /// the changed `button`, pressed `buttons` and viewport coordinates. An
    /// active pointer capture retargets the event to the capturing node.
    pub fn pointer_event(
        &mut self,
        kind: &str,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
        client_x: i32,
        client_y: i32,
        button: i16,
        buttons: u16,
    ) -> Event {
        let target = self
            .pointer_captures
            .get(&pointer_id)
            .map(|capture| capture.node)
            .unwrap_or(node);
        let event = Event::new(kind)
            .with_bubbles(true)
            .with_cancelable(true)
            .with_client(client_x, client_y)
            .with_button(button)
            .with_buttons(buttons)
            .with_pointer(pointer_id, pointer_type, primary);
        self.dispatch_event(target, event)
    }

    /// Dispatch `pointerdown` for a pointer pressed at viewport coordinates.
    /// Mouse pointers also get the compatibility `mousedown` right after
    /// (job 00000660): canvas/page code listening for mouse events must
    /// never depend on pointer events existing.
    pub fn pointer_down(
        &mut self,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
        client_x: i32,
        client_y: i32,
        button: i16,
    ) -> Event {
        let event = self.pointer_event(
            "pointerdown",
            node,
            pointer_id,
            pointer_type,
            primary,
            client_x,
            client_y,
            button,
            button_mask(button),
        );
        if pointer_type == "mouse" {
            self.mouse_down(node, client_x, client_y, button);
        }
        event
    }

    /// Dispatch a bubbling, cancelable `mousedown` with `button` and its
    /// buttons bitmask (job 00000660).
    pub fn mouse_down(&mut self, node: NodeId, client_x: i32, client_y: i32, button: i16) -> Event {
        self.mouse_pointer_event("mousedown", node, client_x, client_y, button, button_mask(button))
    }

    /// Dispatch a bubbling, cancelable `mouseup` for a released button
    /// (job 00000660).
    pub fn mouse_up(&mut self, node: NodeId, client_x: i32, client_y: i32, button: i16) -> Event {
        self.mouse_pointer_event("mouseup", node, client_x, client_y, button, button_mask(button))
    }

    /// Dispatch a bubbling, cancelable `mousemove` with the currently
    /// pressed `buttons` bitmask (job 00000660).
    pub fn mouse_move(&mut self, node: NodeId, client_x: i32, client_y: i32, buttons: u16) -> Event {
        self.mouse_pointer_event("mousemove", node, client_x, client_y, -1, buttons)
    }

    fn mouse_pointer_event(
        &mut self,
        kind: &str,
        node: NodeId,
        client_x: i32,
        client_y: i32,
        button: i16,
        buttons: u16,
    ) -> Event {
        let event = Event::new(kind)
            .with_bubbles(true)
            .with_cancelable(true)
            .with_client(client_x, client_y)
            .with_button(button)
            .with_buttons(buttons);
        self.dispatch_event(node, event)
    }

    /// Dispatch `pointermove` with the currently pressed `buttons`.
    pub fn pointer_move(
        &mut self,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
        client_x: i32,
        client_y: i32,
        buttons: u16,
    ) -> Event {
        // Implicit capture (job 00000660): while a host press is active,
        // moves keep targeting the press element even off its rect.
        let node = self.press_target.map(|(pressed, _)| pressed).unwrap_or(node);
        let event = self.pointer_event(
            "pointermove",
            node,
            pointer_id,
            pointer_type,
            primary,
            client_x,
            client_y,
            -1,
            buttons,
        );
        if pointer_type == "mouse" {
            self.mouse_move(node, client_x, client_y, buttons);
        }
        event
    }

    /// Dispatch `pointerup` for a released pointer (no buttons remain down).
    pub fn pointer_up(
        &mut self,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
        client_x: i32,
        client_y: i32,
        button: i16,
    ) -> Event {
        let node = self.press_target.map(|(pressed, _)| pressed).unwrap_or(node);
        let event = self.pointer_event(
            "pointerup",
            node,
            pointer_id,
            pointer_type,
            primary,
            client_x,
            client_y,
            button,
            0,
        );
        if pointer_type == "mouse" {
            self.mouse_up(node, client_x, client_y, button);
        }
        self.implicit_release_pointer_capture(pointer_id);
        event
    }

    /// Dispatch `pointercancel` for a pointer the host cancelled.
    pub fn pointer_cancel(
        &mut self,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        let event = self.pointer_event(
            "pointercancel",
            node,
            pointer_id,
            pointer_type,
            primary,
            client_x,
            client_y,
            -1,
            0,
        );
        self.implicit_release_pointer_capture(pointer_id);
        event
    }

    /// Dispatch a touch event (`touchstart`/`touchmove`/`touchend`/
    /// `touchcancel`) carrying its touch pointer identity and coordinates.
    pub fn touch_event(
        &mut self,
        kind: &str,
        node: NodeId,
        pointer_id: u32,
        client_x: i32,
        client_y: i32,
        buttons: u16,
    ) -> Event {
        let event = Event::new(kind)
            .with_bubbles(true)
            .with_cancelable(true)
            .with_client(client_x, client_y)
            .with_button(-1)
            .with_buttons(buttons)
            .with_pointer(pointer_id, "touch", true);
        self.dispatch_event(node, event)
    }

    pub fn touch_start(
        &mut self,
        node: NodeId,
        pointer_id: u32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.touch_event("touchstart", node, pointer_id, client_x, client_y, 1)
    }

    pub fn touch_move(
        &mut self,
        node: NodeId,
        pointer_id: u32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.touch_event("touchmove", node, pointer_id, client_x, client_y, 1)
    }

    pub fn touch_end(
        &mut self,
        node: NodeId,
        pointer_id: u32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.touch_event("touchend", node, pointer_id, client_x, client_y, 0)
    }

    pub fn touch_cancel(
        &mut self,
        node: NodeId,
        pointer_id: u32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.touch_event("touchcancel", node, pointer_id, client_x, client_y, 0)
    }

    /// Dispatch a bubbling, cancelable `wheel` at viewport coordinates with
    /// its scroll deltas.
    pub fn wheel(
        &mut self,
        node: NodeId,
        delta_x: i32,
        delta_y: i32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        let event = Event::new("wheel")
            .with_bubbles(true)
            .with_cancelable(true)
            .with_client(client_x, client_y)
            .with_delta(delta_x, delta_y);
        self.dispatch_event(node, event)
    }

    fn mouse_move_event(
        &mut self,
        node: NodeId,
        kind: &str,
        bubbles: bool,
        cancelable: bool,
        related: Option<NodeId>,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        let mut event = Event::new(kind)
            .with_bubbles(bubbles)
            .with_cancelable(cancelable)
            .with_client(client_x, client_y);
        if let Some(related) = related {
            event = event.with_related_target(related);
        }
        self.dispatch_event(node, event)
    }

    fn invoke_listeners(
        &mut self,
        snapshot: &[SnapshotEntry],
        event: &mut Event,
        node: NodeId,
        phase: EventPhase,
        capture: bool,
    ) {
        for (id, listener_node, listener_capture, once, callback) in snapshot {
            if event.immediate_stopped {
                break;
            }
            if *listener_node != node || *listener_capture != capture {
                continue;
            }
            if !self.listeners.contains_key(id) {
                continue;
            }
            if *once {
                self.listeners.remove(id);
            }
            event.current_target = Some(node);
            event.phase = phase;
            if let Ok(mut callback) = callback.try_borrow_mut() {
                (callback)(event, self);
            }
        }
    }
}

fn button_mask(button: i16) -> u16 {
    if button >= 0 {
        1u16 << button.min(15)
    } else {
        0
    }
}

#[cfg(test)]
mod tests {
    use std::cell::{Cell, RefCell};
    use std::rc::Rc;

    use super::*;
    use crate::dom::Dom;

    fn log() -> (Rc<RefCell<Vec<String>>>, Rc<RefCell<Vec<String>>>) {
        let seen = Rc::new(RefCell::new(Vec::new()));
        (seen.clone(), seen)
    }

    #[test]
    fn dispatch_runs_capture_target_and_bubble_in_order() {
        let mut dom = Dom::parse("<div id=\"outer\"><button id=\"go\">Go</button></div>");
        let outer = dom.get_element_by_id("outer").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let (sink, seen) = log();

        let capture_sink = sink.clone();
        dom.add_event_listener(outer, "click", true, move |event, _| {
            capture_sink.borrow_mut().push(format!("outer:{:?}", event.phase));
        });
        let target_sink = sink.clone();
        dom.add_event_listener(go, "click", false, move |event, _| {
            target_sink.borrow_mut().push(format!("button:{:?}", event.phase));
        });
        let bubble_sink = sink.clone();
        dom.add_event_listener(outer, "click", false, move |event, _| {
            bubble_sink.borrow_mut().push(format!("outer:{:?}", event.phase));
        });

        let event = dom.dispatch_event(go, Event::new("click"));
        assert_eq!(event.target, Some(go));
        assert_eq!(event.default_prevented, false);
        assert_eq!(
            *seen.borrow(),
            vec!["outer:Capture", "button:Target", "outer:Bubbling"]
        );
    }

    #[test]
    fn stop_propagation_prevent_default_and_once_work() {
        let mut dom = Dom::parse("<div id=\"outer\"><button id=\"go\">Go</button></div>");
        let outer = dom.get_element_by_id("outer").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let hits = Rc::new(RefCell::new(0usize));
        let once_hits = hits.clone();
        dom.add_once_listener(go, "click", false, move |event, _| {
            *once_hits.borrow_mut() += 1;
            event.prevent_default();
            event.stop_propagation();
        });
        let outer_hits = hits.clone();
        dom.add_event_listener(outer, "click", false, move |_, _| {
            *outer_hits.borrow_mut() += 100;
        });

        let first = dom.dispatch_event(go, Event::new("click"));
        assert!(first.default_prevented);
        assert!(first.propagation_stopped);
        assert_eq!(*hits.borrow(), 1, "bubbling stopped and once ran once");
        let second = dom.dispatch_event(go, Event::new("click"));
        assert!(!second.default_prevented, "the once listener is gone");
        assert_eq!(*hits.borrow(), 101, "the outer listener now sees the bubble");
        assert_eq!(dom.listener_count(), 1);
    }

    #[test]
    fn stop_propagation_keeps_same_target_listeners_but_stop_immediate_does_not() {
        let mut dom = Dom::parse("<div id=\"outer\"><button id=\"go\">Go</button></div>");
        let outer = dom.get_element_by_id("outer").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let hits = Rc::new(RefCell::new(Vec::<String>::new()));
        let first_hits = hits.clone();
        dom.add_event_listener(go, "click", false, move |event, _| {
            first_hits.borrow_mut().push("first".into());
            event.stop_propagation();
        });
        let second_hits = hits.clone();
        dom.add_event_listener(go, "click", false, move |_, _| {
            second_hits.borrow_mut().push("second".into());
        });
        let outer_hits = hits.clone();
        dom.add_event_listener(outer, "click", false, move |_, _| {
            outer_hits.borrow_mut().push("outer".into());
        });
        dom.dispatch_event(go, Event::new("click"));
        assert_eq!(*hits.borrow(), vec!["first", "second"]);

        *hits.borrow_mut() = Vec::new();
        let immediate_hits = hits.clone();
        dom.add_event_listener(go, "click", true, move |event, _| {
            immediate_hits.borrow_mut().push("immediate".into());
            event.stop_immediate_propagation();
        });
        dom.dispatch_event(go, Event::new("click"));
        assert_eq!(*hits.borrow(), vec!["immediate"]);
    }

    #[test]
    fn removing_a_listener_during_dispatch_skips_it() {
        let mut dom = Dom::parse("<button id=\"go\">Go</button>");
        let go = dom.get_element_by_id("go").unwrap();
        let hits = Rc::new(RefCell::new(Vec::<String>::new()));
        let second_id = Rc::new(Cell::new(0u64));
        let second_flag = second_id.clone();
        let first_hits = hits.clone();
        dom.add_event_listener(go, "click", false, move |_, dom| {
            dom.remove_event_listener(second_flag.get());
            first_hits.borrow_mut().push("first".into());
        });
        let second_hits = hits.clone();
        let id = dom.add_event_listener(go, "click", false, move |_, _| {
            second_hits.borrow_mut().push("second".into());
        });
        second_id.set(id);
        dom.dispatch_event(go, Event::new("click"));
        assert_eq!(*hits.borrow(), vec!["first"]);
    }

    #[test]
    fn reentrant_dispatch_uses_the_live_listener_store() {
        let mut dom = Dom::parse("<div id=\"a\"></div><div id=\"b\"></div>");
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let hits = Rc::new(RefCell::new(Vec::<String>::new()));
        let a_hits = hits.clone();
        dom.add_event_listener(a, "click", false, move |_, dom| {
            a_hits.borrow_mut().push("outer".into());
            dom.dispatch_event(b, Event::new("click").with_bubbles(false));
        });
        let b_hits = hits.clone();
        dom.add_event_listener(b, "click", false, move |_, _| {
            b_hits.borrow_mut().push("inner".into());
        });
        dom.dispatch_event(a, Event::new("click").with_bubbles(false));
        assert_eq!(*hits.borrow(), vec!["outer", "inner"]);
    }

    #[test]
    fn event_path_lists_target_to_root() {
        let mut dom = Dom::parse("<div id=\"outer\"><button id=\"go\">Go</button></div>");
        let outer = dom.get_element_by_id("outer").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let seen = Rc::new(RefCell::new(Vec::<Vec<usize>>::new()));
        let sink = seen.clone();
        dom.add_event_listener(go, "click", false, move |event, _| {
            sink.borrow_mut().push(event.composed_path().to_vec());
        });
        dom.dispatch_event(go, Event::new("click"));
        assert_eq!(*seen.borrow(), vec![vec![go, outer, crate::dom::DOCUMENT]]);
    }

    #[test]
    fn listeners_can_mutate_the_dom_during_dispatch() {
        let mut dom = Dom::parse("<div id=\"box\"></div>");
        let box_id = dom.get_element_by_id("box").unwrap();
        dom.add_event_listener(box_id, "click", false, move |_, dom| {
            let child = dom.create_element("span");
            dom.set_text_content(child, "added").unwrap();
            dom.append_child(box_id, child).unwrap();
        });
        dom.dispatch_event(box_id, Event::new("click"));
        assert_eq!(dom.text_content(box_id), "added");
        assert!(dom.is_dirty());
    }

    #[test]
    fn non_bubbling_events_skip_ancestors() {
        let mut dom = Dom::parse("<div id=\"outer\"><input id=\"field\"></div>");
        let outer = dom.get_element_by_id("outer").unwrap();
        let field = dom.get_element_by_id("field").unwrap();
        let hits = Rc::new(RefCell::new(0usize));
        let outer_hits = hits.clone();
        dom.add_event_listener(outer, "focus", false, move |_, _| {
            *outer_hits.borrow_mut() += 1;
        });
        dom.dispatch_event(field, Event::new("focus").with_bubbles(false));
        assert_eq!(*hits.borrow(), 0);
        dom.dispatch_event(field, Event::new("focus").with_bubbles(true));
        assert_eq!(*hits.borrow(), 1);
    }

    #[test]
    fn cancel_bubble_stops_propagation_and_related_target_is_kept() {
        let mut dom = Dom::parse("<div id=\"outer\"><button id=\"go\">Go</button></div>");
        let outer = dom.get_element_by_id("outer").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let seen = Rc::new(RefCell::new(Vec::<String>::new()));
        let outer_seen = seen.clone();
        dom.add_event_listener(outer, "click", false, move |event, _| {
            outer_seen
                .borrow_mut()
                .push(format!("outer:related={:?}", event.related_target));
        });
        let inner_seen = seen.clone();
        dom.add_event_listener(go, "click", false, move |event, _| {
            event.cancel_bubble();
            inner_seen.borrow_mut().push(format!(
                "inner:cancel={}:related={:?}",
                event.cancel_bubble, event.related_target
            ));
        });
        let event = dom.dispatch_event(go, Event::new("click").with_related_target(outer));
        assert!(event.cancel_bubble && event.propagation_stopped);
        assert_eq!(event.related_target, Some(outer));
        assert_eq!(
            *seen.borrow(),
            vec![format!("inner:cancel=true:related=Some({outer})")],
            "the outer bubble never runs"
        );

        let mut stopped = Event::new("click");
        stopped.stop_propagation();
        assert!(stopped.cancel_bubble && stopped.propagation_stopped);
    }

    #[test]
    fn key_and_modifiers_ride_the_event() {
        let mut dom = Dom::parse("<input id=\"field\">");
        let field = dom.get_element_by_id("field").unwrap();
        let seen = Rc::new(RefCell::new(Vec::<String>::new()));
        let sink = seen.clone();
        dom.add_event_listener(field, "keydown", false, move |event, _| {
            sink.borrow_mut().push(format!(
                "{}:{}:{}{}",
                event.kind,
                event.key.clone().unwrap_or_default(),
                if event.modifiers.ctrl { "C" } else { "-" },
                if event.modifiers.shift { "S" } else { "-" }
            ));
        });
        let modifiers = Modifiers::default().ctrl().shift();
        let event = dom.dispatch_event(
            field,
            Event::new("keydown").with_key("a").with_modifiers(modifiers),
        );
        assert_eq!(event.key.as_deref(), Some("a"));
        assert_eq!(event.modifiers, modifiers);
        assert_eq!(*seen.borrow(), vec!["keydown:a:CS".to_string()]);
        assert_eq!(Modifiers::new(), Modifiers::default());
    }

    #[test]
    fn input_event_fields_ride_the_event() {
        let mut dom = Dom::parse("<input id=\"field\">");
        let field = dom.get_element_by_id("field").unwrap();
        let seen = Rc::new(RefCell::new(Vec::<String>::new()));
        let sink = seen.clone();
        dom.add_event_listener(field, "beforeinput", false, move |event, _| {
            sink.borrow_mut().push(format!(
                "{}:{:?}:{:?}",
                event.kind, event.input_type, event.data
            ));
        });
        let event = dom.dispatch_event(
            field,
            Event::new("beforeinput")
                .with_input_type("insertText")
                .with_data("ab"),
        );
        assert_eq!(event.input_type.as_deref(), Some("insertText"));
        assert_eq!(event.data.as_deref(), Some("ab"));
        assert_eq!(
            *seen.borrow(),
            vec!["beforeinput:Some(\"insertText\"):Some(\"ab\")".to_string()]
        );
    }

    #[test]
    fn mouse_pointer_and_wheel_fields_ride_the_event() {
        let mut dom = Dom::parse("<canvas id=\"view\"></canvas>");
        let view = dom.get_element_by_id("view").unwrap();
        let seen = Rc::new(RefCell::new(Vec::<String>::new()));
        let sink = seen.clone();
        dom.add_event_listener(view, "pointerdown", false, move |event, _| {
            sink.borrow_mut().push(format!(
                "{}:{}:{}:{}:{}:{:?}:{:?}",
                event.kind,
                event.button,
                event.buttons,
                event.client_x,
                event.client_y,
                event.pointer_id,
                event.pointer_type
            ));
        });
        let event = dom.dispatch_event(
            view,
            Event::new("pointerdown")
                .with_button(0)
                .with_buttons(1)
                .with_client(12, 34)
                .with_screen(120, 340)
                .with_pointer(7, "pen", true),
        );
        assert_eq!(event.button, 0);
        assert_eq!(event.buttons, 1);
        assert_eq!((event.client_x, event.client_y), (12, 34));
        assert_eq!((event.screen_x, event.screen_y), (120, 340));
        assert_eq!(event.pointer_id, Some(7));
        assert_eq!(event.pointer_type.as_deref(), Some("pen"));
        assert_eq!(event.is_primary, Some(true));
        assert_eq!(
            *seen.borrow(),
            vec!["pointerdown:0:1:12:34:Some(7):Some(\"pen\")".to_string()]
        );

        let wheel = Event::new("wheel").with_delta(-3, 5);
        assert_eq!((wheel.delta_x, wheel.delta_y), (-3, 5));
        let plain = Event::new("click");
        assert_eq!(plain.button, -1);
        assert_eq!(plain.buttons, 0);
        assert_eq!(plain.pointer_id, None);
        assert_eq!(plain.is_primary, None);
    }

    #[test]
    fn submitter_rides_the_submit_event() {
        let mut dom = Dom::parse("<form id=\"f\"><button id=\"go\">Go</button></form>");
        let form = dom.get_element_by_id("f").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let seen = Rc::new(RefCell::new(Vec::<String>::new()));
        let sink = seen.clone();
        dom.add_event_listener(form, "submit", false, move |event, _| {
            sink.borrow_mut()
                .push(format!("{}:{:?}", event.kind, event.submitter));
        });
        let event = dom.dispatch_event(form, Event::new("submit").with_submitter(go));
        assert_eq!(event.submitter, Some(go));
        assert_eq!(*seen.borrow(), vec![format!("submit:Some({go})")]);
    }

    #[test]
    fn mouse_over_out_enter_leave_and_dblclick_dispatch() {
        let mut dom = Dom::parse("<div id=\"outer\"><button id=\"go\">Go</button></div>");
        let outer = dom.get_element_by_id("outer").unwrap();
        let go = dom.get_element_by_id("go").unwrap();
        let seen = Rc::new(RefCell::new(Vec::<String>::new()));
        for kind in ["mouseover", "mouseout", "mouseenter", "mouseleave", "dblclick"] {
            let sink = seen.clone();
            dom.add_event_listener(outer, kind, false, move |event, _| {
                sink.borrow_mut().push(format!(
                    "{}:{:?}:{:?}:{},{},{}:{}",
                    event.kind,
                    event.target,
                    event.related_target,
                    event.client_x,
                    event.client_y,
                    event.button,
                    event.buttons
                ));
            });
        }

        let over = dom.mouse_over(go, Some(outer), 10, 20);
        assert!(over.bubbles && over.cancelable);
        assert_eq!(over.related_target, Some(outer));
        assert_eq!((over.client_x, over.client_y), (10, 20));
        assert_eq!(over.button, -1);

        let enter = dom.mouse_enter(go, Some(outer), 10, 20);
        assert!(!enter.bubbles && !enter.cancelable);
        assert_eq!(enter.related_target, Some(outer));

        let out = dom.mouse_out(go, None, 11, 21);
        assert!(out.bubbles && out.cancelable);
        assert_eq!(out.related_target, None);

        let leave = dom.mouse_leave(go, Some(outer), 11, 21);
        assert!(!leave.bubbles && !leave.cancelable);

        let dbl = dom.double_click(go, 5, 6, 2);
        assert_eq!((dbl.button, dbl.buttons), (2, 4));
        assert_eq!((dbl.client_x, dbl.client_y), (5, 6));

        assert_eq!(
            *seen.borrow(),
            vec![
                format!("mouseover:Some({go}):Some({outer}):10,20,-1:0"),
                format!("mouseout:Some({go}):None:11,21,-1:0"),
                format!("dblclick:Some({go}):None:5,6,2:4"),
            ],
            "mouseenter/mouseleave do not bubble; the others do"
        );
    }

    #[test]
    fn drag_session_transfers_data_and_respects_acceptance() {
        let mut data = DataTransfer::new();
        data.set_data("text/plain", "hello");
        data.set_data("text/uri-list", "https://example.test/a");
        data.add_file("report.pdf");
        assert_eq!(data.get_data("text/plain"), "hello");
        assert_eq!(data.get_data("TEXT/PLAIN"), "hello");
        assert_eq!(
            data.types(),
            vec![
                "text/plain".to_string(),
                "text/uri-list".to_string(),
                "files".to_string()
            ]
        );
        assert_eq!(data.get_data("missing"), "");
        assert_eq!(data.items().len(), 2);
        data.set_data("text/plain", "updated");
        assert_eq!(data.get_data("text/plain"), "updated");
        data.clear_data(Some("text/uri-list"));
        assert_eq!(
            data.types(),
            vec!["text/plain".to_string(), "files".to_string()]
        );
        data.clear_data(None);
        assert_eq!(data.types(), vec!["files".to_string()]);
        data.set_data("", "ignored");
        assert_eq!(data.types(), vec!["files".to_string()]);

        let mut dom = Dom::parse(
            "<div id=\"src\">Drag me</div><div id=\"dst\">Drop here</div><div id=\"nope\"></div>",
        );
        let src = dom.get_element_by_id("src").unwrap();
        let dst = dom.get_element_by_id("dst").unwrap();
        let nope = dom.get_element_by_id("nope").unwrap();
        let seen = Rc::new(RefCell::new(Vec::new()));
        let log = seen.clone();
        dom.add_event_listener(src, "dragstart", false, move |event, _| {
            log.borrow_mut().push(format!(
                "start:{}",
                event
                    .data_transfer
                    .as_ref()
                    .unwrap()
                    .get_data("text/plain")
            ));
        });
        let log = seen.clone();
        dom.add_event_listener(dst, "dragover", false, move |event, _| {
            log.borrow_mut().push("over".to_string());
            event.prevent_default();
        });
        let log = seen.clone();
        dom.add_event_listener(dst, "drop", false, move |event, _| {
            log.borrow_mut().push(format!(
                "drop:{}",
                event
                    .data_transfer
                    .as_ref()
                    .unwrap()
                    .get_data("text/plain")
            ));
        });
        let log = seen.clone();
        dom.add_event_listener(src, "dragend", false, move |_event, _| {
            log.borrow_mut().push("end".to_string());
        });

        let mut session = DragSession::new();
        let mut payload = DataTransfer::new();
        payload.set_data("text/plain", "hello");
        assert!(session.start(&mut dom, src, payload));
        assert_eq!(session.source(), Some(src));
        assert!(session.is_active());
        assert_eq!(session.data().get_data("text/plain"), "hello");
        assert!(!session.enter(&mut dom, nope, 1, 2));
        assert!(session.over(&mut dom, dst, 5, 6));
        assert_eq!(session.target(), Some(dst));
        let delivered = session.drop(&mut dom, dst, 5, 6).unwrap();
        assert_eq!(delivered.get_data("text/plain"), "hello");
        session.end(&mut dom);
        assert!(!session.is_active());
        assert!(session.drop(&mut dom, dst, 5, 6).is_none());
        assert_eq!(
            *seen.borrow(),
            vec!["start:hello", "over", "drop:hello", "end"]
        );

        let mut cancelled_dom = Dom::parse("<div id=\"s\"></div><div id=\"d\"></div>");
        let s2 = cancelled_dom.get_element_by_id("s").unwrap();
        let d2 = cancelled_dom.get_element_by_id("d").unwrap();
        cancelled_dom.add_event_listener(s2, "dragstart", false, |event, _| {
            event.prevent_default();
        });
        let mut cancelled = DragSession::new();
        assert!(!cancelled.start(&mut cancelled_dom, s2, DataTransfer::new()));
        assert!(!cancelled.is_active());
        assert!(!cancelled.over(&mut cancelled_dom, d2, 0, 0));
        assert!(cancelled.drop(&mut cancelled_dom, d2, 0, 0).is_none());
    }

    #[test]
    fn drag_hub_host_functions_and_shim_cross_the_runtime_seam() {
        use crate::runtime::test_support::RecordingRuntime;
        let hub = DragHub::new();
        let mut runtime = RecordingRuntime::new();
        hub.install_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("globalThis.DataTransfer")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("DragEvent")));
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("jawnosDrag")));
        runtime
            .call_global(
                "__jawn_drag_set_data",
                &["text/plain".into(), "hello".into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_drag_get_data", &["text/plain".into()])
                .unwrap(),
            JsValue::String("hello".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_drag_get_data", &["missing".into()])
                .unwrap(),
            JsValue::String(String::new())
        );
        assert_eq!(
            runtime.call_global("__jawn_drag_types", &[]).unwrap(),
            JsValue::String("[\"text/plain\"]".into())
        );
        runtime
            .call_global("__jawn_drag_add_file", &["report.pdf".into()])
            .unwrap();
        assert_eq!(
            runtime.call_global("__jawn_drag_types", &[]).unwrap(),
            JsValue::String("[\"text/plain\",\"files\"]".into())
        );
        assert_eq!(
            runtime.call_global("__jawn_drag_files", &[]).unwrap(),
            JsValue::String("[\"report.pdf\"]".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_drag_drop_effect", &["move".into()])
                .unwrap(),
            JsValue::String("move".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_drag_effect_allowed", &["copy".into()])
                .unwrap(),
            JsValue::String("copy".into())
        );
        runtime
            .call_global("__jawn_drag_clear_data", &["text/plain".into()])
            .unwrap();
        assert_eq!(
            runtime.call_global("__jawn_drag_types", &[]).unwrap(),
            JsValue::String("[\"files\"]".into())
        );
        runtime.call_global("__jawn_drag_reset", &[]).unwrap();
        assert_eq!(
            runtime.call_global("__jawn_drag_types", &[]).unwrap(),
            JsValue::String("[]".into())
        );
        assert_eq!(
            runtime.call_global("__jawn_drag_drop_effect", &[]).unwrap(),
            JsValue::String("none".into())
        );
        let hub2 = DragHub::with_data(DataTransfer::new());
        hub2.set_data("text/uri-list", "https://example.test");
        assert_eq!(hub2.get_data("text/uri-list"), "https://example.test");
        assert!(hub.snapshot().types().is_empty());
        let session = DragSession::new();
        assert!(session.hub().snapshot().is_empty());
    }

    #[test]
    fn pointer_capture_retargets_moves_and_releases() {
        let mut dom = Dom::parse("<div id=\"a\"></div><div id=\"b\"><span id=\"s\"></span></div>");
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let s = dom.get_element_by_id("s").unwrap();
        let seen = Rc::new(RefCell::new(Vec::new()));
        let s1 = seen.clone();
        dom.add_event_listener(a, "gotpointercapture", false, move |event, _| {
            s1.borrow_mut()
                .push(format!("got:{}:{}", event.pointer_id.unwrap_or(99), event.target == Some(a)));
        });
        let s2 = seen.clone();
        dom.add_event_listener(a, "lostpointercapture", false, move |event, _| {
            s2.borrow_mut()
                .push(format!("lost:{}:{}", event.pointer_id.unwrap_or(99), event.target == Some(a)));
        });
        let s3 = seen.clone();
        dom.add_event_listener(a, "pointermove", false, move |event, _| {
            s3.borrow_mut()
                .push(format!("move:a:{}", event.target == Some(a)));
        });
        let s4 = seen.clone();
        dom.add_event_listener(s, "pointermove", false, move |_event, _| {
            s4.borrow_mut().push("move:s".to_string());
        });
        let s5 = seen.clone();
        dom.add_event_listener(a, "pointerup", false, move |event, _| {
            s5.borrow_mut()
                .push(format!("up:a:{}", event.target == Some(a)));
        });
        let s6 = seen.clone();
        dom.add_event_listener(b, "gotpointercapture", false, move |_event, _| {
            s6.borrow_mut().push("got:b".to_string());
        });

        assert!(!dom.release_pointer_capture(a, 5));
        assert!(dom.set_pointer_capture_as(a, 5, "pen", true));
        assert!(dom.has_pointer_capture(a, 5));
        assert!(!dom.has_pointer_capture(b, 5));
        assert!(!dom.set_pointer_capture_as(b, 5, "pen", true));
        let event = dom.pointer_move(s, 5, "pen", true, 10, 20, 1);
        assert_eq!(event.target, Some(a));
        assert_eq!(event.pointer_type.as_deref(), Some("pen"));
        assert_eq!(dom.pointer_capture(5), Some(a));
        let event = dom.pointer_up(s, 5, "pen", true, 10, 20, 0);
        assert_eq!(event.target, Some(a));
        assert_eq!(dom.pointer_capture(5), None);
        assert!(!dom.has_pointer_capture(a, 5));

        assert!(dom.set_pointer_capture(b, 5));
        assert!(!dom.release_pointer_capture(a, 5));
        assert!(dom.release_pointer_capture(b, 5));
        assert_eq!(dom.pointer_capture(5), None);
        assert_eq!(
            seen.borrow().as_slice(),
            [
                "got:5:true",
                "move:a:true",
                "up:a:true",
                "lost:5:true",
                "got:b",
            ]
        );
    }

    #[test]
    fn event_metadata_carries_time_stamp_and_trusted() {
        let mut dom = Dom::parse("<button id=\"b\">Go</button>");
        let b = dom.get_element_by_id("b").unwrap();
        let seen = Rc::new(RefCell::new(None));
        let sink = seen.clone();
        dom.add_event_listener(b, "click", false, move |event, _| {
            *sink.borrow_mut() = Some((event.time_stamp, event.is_trusted));
        });
        let event = Dom::parse("<button id=\"b\">Go</button>");
        let _ = event;
        dom.dispatch_event(
            b,
            Event::new("click")
                .with_time_stamp(1234.5)
                .with_is_trusted(true),
        );
        assert_eq!(*seen.borrow(), Some((1234.5, true)));
        let plain = Event::new("click");
        assert_eq!(plain.time_stamp, 0.0);
        assert!(!plain.is_trusted);
    }
}
