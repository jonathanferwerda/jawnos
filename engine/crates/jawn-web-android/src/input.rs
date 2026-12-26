//! Android touch input for `jawn-web` (A8).
//!
//! Android's `MotionEvent` is reduced to the phases and pointers this host
//! needs, hit-tested against the laid-out element boxes and dispatched through
//! the DOM as `PointerEvent`s (pointer type `touch`), with a `click` and its
//! default action when a single finger goes down and up on the same target
//! without leaving the tap slop. The hit test and phase mapping are pure Rust
//! and run on any host.

use jawn_web::{layout_element_boxes, Event, JsRuntime, NodeId, Page, DOCUMENT};

use crate::dispatch_event_to_js_only;

/// Movement past this many pixels turns a tap into a drag (no click on up).
pub const TAP_SLOP_PX: i32 = 8;

/// One Android touch phase after action-mask decoding.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AndroidTouchPhase {
    Down,
    Move,
    Up,
    Cancel,
}

impl AndroidTouchPhase {
    /// Decode `MotionEvent.getActionMasked()` values used by the app shim:
    /// `ACTION_DOWN`/`ACTION_POINTER_DOWN`, `ACTION_MOVE`, `ACTION_UP`/
    /// `ACTION_POINTER_UP` and `ACTION_CANCEL`.
    pub fn from_action_mask(action: i32) -> Option<AndroidTouchPhase> {
        match action {
            0 | 5 => Some(AndroidTouchPhase::Down),
            1 | 6 => Some(AndroidTouchPhase::Up),
            2 => Some(AndroidTouchPhase::Move),
            3 => Some(AndroidTouchPhase::Cancel),
            _ => None,
        }
    }
}

/// One touch sample as the host receives it from JNI.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TouchEvent {
    pub pointer_id: i32,
    pub x: i32,
    pub y: i32,
    pub phase: AndroidTouchPhase,
}

/// What one touch sample did on the page.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TouchOutcome {
    /// The DOM node the event targeted (deepest laid-out element containing
    /// the point, else the body).
    pub target: Option<NodeId>,
    /// True when an event was dispatched.
    pub changed: bool,
    /// True when the up released a tap and a `click` was dispatched.
    pub clicked: bool,
    /// True when the down focused an editable control (show the soft keyboard).
    pub needs_keyboard: bool,
}

/// Map an element-index path (as `layout_element_boxes` keys it) back to the
/// live DOM node with the same path from the document root.
pub fn node_from_element_path(dom: &jawn_web::Dom, path: &[usize]) -> Option<NodeId> {
    let mut node = DOCUMENT;
    for &index in path {
        let children = dom.element_children(node);
        node = *children.get(index)?;
    }
    Some(node)
}

/// The deepest laid-out element containing viewport point `(x, y)`.
pub fn hit_test(page: &Page, x: i32, y: i32) -> Option<NodeId> {
    let (width, height) = page.viewport();
    let document = page.document();
    let boxes = layout_element_boxes(&document, &page.stylesheet, width, height);
    let mut best: Option<&jawn_web::ElementBox> = None;
    for element_box in &boxes {
        if element_box.width <= 0 || element_box.height <= 0 {
            continue;
        }
        let inside = x >= element_box.x
            && y >= element_box.y
            && x < element_box.x + element_box.width
            && y < element_box.y + element_box.height;
        if !inside {
            continue;
        }
        if best.map_or(true, |current| element_box.path.len() >= current.path.len()) {
            best = Some(element_box);
        }
    }
    best.and_then(|element_box| node_from_element_path(&page.dom, &element_box.path))
        .or_else(|| page.dom.body())
        .or_else(|| page.dom.document_element())
}

#[derive(Clone, Copy, Debug)]
struct ActiveTouch {
    pointer_id: i32,
    target: Option<NodeId>,
    start_x: i32,
    start_y: i32,
    moved: bool,
}

/// Tracks the primary finger, hit-tests each phase and dispatches pointer and
/// click events into the page.
#[derive(Clone, Debug, Default)]
pub struct TouchAdapter {
    active: Option<ActiveTouch>,
}

impl TouchAdapter {
    pub fn new() -> TouchAdapter {
        TouchAdapter::default()
    }

    pub fn is_down(&self) -> bool {
        self.active.is_some()
    }

    pub fn active_pointer(&self) -> Option<i32> {
        self.active.map(|active| active.pointer_id)
    }

    /// Apply one Android touch sample to `page`.
    pub fn handle(
        &mut self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        touch: TouchEvent,
    ) -> TouchOutcome {
        match touch.phase {
            AndroidTouchPhase::Down => self.down(page, runtime, touch),
            AndroidTouchPhase::Move => self.move_(page, runtime, touch),
            AndroidTouchPhase::Up => self.up(page, runtime, touch),
            AndroidTouchPhase::Cancel => self.cancel(page, runtime, touch),
        }
    }

    fn down(
        &mut self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        touch: TouchEvent,
    ) -> TouchOutcome {
        let target = hit_test(page, touch.x, touch.y);
        let mut needs_keyboard = false;
        if let Some(node) = target {
            if page.dom.is_focusable(node) && page.dom.focus(node) {
                needs_keyboard = page.dom.is_text_editable(node);
            }
        }
        if let Some(node) = target {
            dispatch_pointer(page, runtime, node, touch, "pointerdown", true);
        }
        if self.active.is_none() {
            self.active = Some(ActiveTouch {
                pointer_id: touch.pointer_id,
                target,
                start_x: touch.x,
                start_y: touch.y,
                moved: false,
            });
        }
        TouchOutcome {
            target,
            changed: target.is_some(),
            clicked: false,
            needs_keyboard,
        }
    }

    fn move_(
        &mut self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        touch: TouchEvent,
    ) -> TouchOutcome {
        let Some(active) = self.active else {
            return TouchOutcome::default();
        };
        if active.pointer_id != touch.pointer_id {
            return TouchOutcome::default();
        }
        if let Some(active) = self.active.as_mut() {
            if (touch.x - active.start_x).abs() > TAP_SLOP_PX
                || (touch.y - active.start_y).abs() > TAP_SLOP_PX
            {
                active.moved = true;
            }
        }
        if let Some(node) = active.target {
            dispatch_pointer(page, runtime, node, touch, "pointermove", true);
        }
        TouchOutcome {
            target: active.target,
            changed: active.target.is_some(),
            clicked: false,
            needs_keyboard: false,
        }
    }

    fn up(
        &mut self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        touch: TouchEvent,
    ) -> TouchOutcome {
        let Some(active) = self.active.take() else {
            return TouchOutcome::default();
        };
        if active.pointer_id != touch.pointer_id {
            // A secondary pointer lifted; keep tracking the primary finger.
            self.active = Some(active);
            return TouchOutcome::default();
        }
        let target = active.target;
        if let Some(node) = target {
            dispatch_pointer(page, runtime, node, touch, "pointerup", false);
        }
        let mut clicked = false;
        if !active.moved && target.is_some() && hit_test(page, touch.x, touch.y) == target {
            if let Some(node) = target {
                let click = Event::new("click")
                    .with_bubbles(true)
                    .with_cancelable(true)
                    .with_client(touch.x, touch.y)
                    .with_button(0)
                    .with_buttons(0);
                if page.dom.is_form_control(node) || page.dom.tag(node) == Some("label") {
                    // `click_at` runs the Rust listeners and the form default
                    // action (toggle/submit/reset); notify the JS shim once.
                    let dispatched = page.dom.click_at(node, touch.x, touch.y, 0);
                    dispatch_event_to_js_only(page, runtime, node, &dispatched);
                    clicked = true;
                } else {
                    let returned = page.dispatch_event_to_js(runtime, node, click);
                    clicked = !returned.default_prevented;
                }
            }
        }
        TouchOutcome {
            target,
            changed: target.is_some(),
            clicked,
            needs_keyboard: false,
        }
    }

    fn cancel(
        &mut self,
        page: &mut Page,
        runtime: &mut dyn JsRuntime,
        touch: TouchEvent,
    ) -> TouchOutcome {
        let Some(active) = self.active.take() else {
            return TouchOutcome::default();
        };
        if active.pointer_id == touch.pointer_id {
            if let Some(node) = active.target {
                dispatch_pointer(page, runtime, node, touch, "pointercancel", false);
            }
        } else {
            self.active = Some(active);
            return TouchOutcome::default();
        }
        TouchOutcome {
            target: active.target,
            changed: active.target.is_some(),
            clicked: false,
            needs_keyboard: false,
        }
    }
}

fn dispatch_pointer(
    page: &mut Page,
    runtime: &mut dyn JsRuntime,
    target: NodeId,
    touch: TouchEvent,
    kind: &str,
    pressed: bool,
) {
    let event = Event::new(kind)
        .with_bubbles(true)
        .with_cancelable(true)
        .with_client(touch.x, touch.y)
        .with_pointer(touch.pointer_id.max(0) as u32, "touch", true)
        .with_button(if pressed { 0 } else { -1 })
        .with_buttons(if pressed { 1 } else { 0 });
    page.dispatch_event_to_js(runtime, target, event);
}
