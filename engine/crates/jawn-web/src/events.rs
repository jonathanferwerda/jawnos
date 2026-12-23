//! DOM event dispatch for `jawn-web` (A2).
//!
//! Listeners attach to a [`NodeId`] for an event kind and a capture flag.
//! Dispatch walks the ancestor chain: capture from the root down to the target,
//! the target itself, then bubbling back up while the event bubbles. Listeners
//! can call [`Event::prevent_default`] and [`Event::stop_propagation`] and may
//! mutate the DOM while running. The listener store is taken out of the `Dom`
//! for the duration of dispatch so callbacks receive `&mut Dom` safely.

use std::collections::HashMap;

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
    /// Free-form payload for host events (`input` value, key name, ...).
    pub detail: Option<String>,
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
            detail: None,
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

    pub fn prevent_default(&mut self) {
        if self.cancelable {
            self.default_prevented = true;
        }
    }

    pub fn stop_propagation(&mut self) {
        self.propagation_stopped = true;
    }
}

/// One registered event listener.
pub struct Listener {
    pub(crate) node: NodeId,
    pub(crate) kind: String,
    pub(crate) capture: bool,
    pub(crate) once: bool,
    pub(crate) callback: ListenerCallback,
}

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
        let id = self.next_listener_id;
        self.next_listener_id += 1;
        self.listeners.insert(
            id,
            Listener {
                node,
                kind: kind.to_ascii_lowercase(),
                capture,
                once: false,
                callback: Box::new(callback),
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
        let id = self.add_event_listener(node, kind, capture, callback);
        if let Some(listener) = self.listeners.get_mut(&id) {
            listener.once = true;
        }
        id
    }

    pub fn remove_event_listener(&mut self, id: ListenerId) {
        self.listeners.remove(&id);
    }

    pub fn listener_count(&self) -> usize {
        self.listeners.len()
    }

    /// Dispatch an event at `target`, returning it with `default_prevented`
    /// and `propagation_stopped` set by the listeners that ran.
    pub fn dispatch_event(&mut self, target: NodeId, mut event: Event) -> Event {
        if target >= self.nodes.len() {
            return event;
        }
        event.kind = event.kind.to_ascii_lowercase();
        event.target = Some(target);
        event.default_prevented = false;
        event.propagation_stopped = false;

        // The path is target, parent, ..., document root.
        let mut path = vec![target];
        let mut current = self.parent(target);
        while let Some(parent) = current {
            path.push(parent);
            current = self.parent(parent);
        }

        let mut store = std::mem::take(&mut self.listeners);

        // Capture: root down to (but not including) the target.
        for &node in path.iter().skip(1).rev() {
            if event.propagation_stopped {
                break;
            }
            self.invoke_listeners(&mut store, &mut event, node, EventPhase::Capture, true);
        }
        // Target: capture listeners first, then bubble listeners.
        if !event.propagation_stopped {
            self.invoke_listeners(&mut store, &mut event, target, EventPhase::Target, true);
        }
        if !event.propagation_stopped {
            self.invoke_listeners(&mut store, &mut event, target, EventPhase::Target, false);
        }
        // Bubble: parent up to root.
        if event.bubbles {
            for &node in path.iter().skip(1) {
                if event.propagation_stopped {
                    break;
                }
                self.invoke_listeners(&mut store, &mut event, node, EventPhase::Bubbling, false);
            }
        }

        event.current_target = None;

        // Keep listeners registered during dispatch, then merge the snapshot.
        for (id, listener) in store {
            self.listeners.entry(id).or_insert(listener);
        }
        event
    }

    fn invoke_listeners(
        &mut self,
        store: &mut HashMap<ListenerId, Listener>,
        event: &mut Event,
        node: NodeId,
        phase: EventPhase,
        capture: bool,
    ) {
        let mut ids: Vec<ListenerId> = store
            .iter()
            .filter(|(_, listener)| {
                listener.node == node
                    && listener.capture == capture
                    && listener.kind.eq_ignore_ascii_case(&event.kind)
            })
            .map(|(id, _)| *id)
            .collect();
        ids.sort_unstable();
        for id in ids {
            if event.propagation_stopped {
                break;
            }
            event.current_target = Some(node);
            event.phase = phase;
            let once = match store.get(&id) {
                Some(listener) => listener.once,
                None => continue,
            };
            if once {
                let mut listener = match store.remove(&id) {
                    Some(listener) => listener,
                    None => continue,
                };
                (listener.callback)(event, self);
            } else if let Some(listener) = store.get_mut(&id) {
                (listener.callback)(event, self);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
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
}
