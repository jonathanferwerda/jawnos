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

use crate::dom::{Dom, NodeId};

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

/// One event crossing the DOM.
#[derive(Clone, Debug, PartialEq, Eq)]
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

    /// Dispatch a bubbling, cancelable pointer event with pointer identity/type,
    /// the changed `button`, pressed `buttons` and viewport coordinates.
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
        let event = Event::new(kind)
            .with_bubbles(true)
            .with_cancelable(true)
            .with_client(client_x, client_y)
            .with_button(button)
            .with_buttons(buttons)
            .with_pointer(pointer_id, pointer_type, primary);
        self.dispatch_event(node, event)
    }

    /// Dispatch `pointerdown` for a pointer pressed at viewport coordinates.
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
        self.pointer_event(
            "pointerdown",
            node,
            pointer_id,
            pointer_type,
            primary,
            client_x,
            client_y,
            button,
            button_mask(button),
        )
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
        self.pointer_event(
            "pointermove",
            node,
            pointer_id,
            pointer_type,
            primary,
            client_x,
            client_y,
            -1,
            buttons,
        )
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
        self.pointer_event(
            "pointerup",
            node,
            pointer_id,
            pointer_type,
            primary,
            client_x,
            client_y,
            button,
            0,
        )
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
        self.pointer_event(
            "pointercancel",
            node,
            pointer_id,
            pointer_type,
            primary,
            client_x,
            client_y,
            -1,
            0,
        )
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
}
