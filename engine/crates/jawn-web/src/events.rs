//! DOM event dispatch for `jawn-web` (A2).
//!
//! Listeners attach to a [`NodeId`] for an event kind and a capture flag.
//! Dispatch walks the ancestor chain: capture from the root down to the target,
//! the target itself, then bubbling back up while the event bubbles. Listeners
//! can call [`Event::prevent_default`], [`Event::stop_propagation`] and
//! [`Event::stop_immediate_propagation`], inspect the event path and mutate the
//! DOM while running. Callbacks share a cell with the listener store so a
//! listener can be removed mid-dispatch and a listener can dispatch another
//! event re-entrantly.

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
        event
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
}
