//! The runnable engine host: one retained scene, one frame target and
//! damage-driven frames.
//!
//! `Host` owns the scene and the CPU framebuffer. A platform presenter (the
//! optional `wayland` feature's `WaylandHost`, or the Android adapter later)
//! calls `render()` only when the scene is dirty and presents only the returned
//! damage rectangle. When the scene is idle, `render()` returns `None` and no
//! frame is produced.

use std::collections::VecDeque;

use crate::geometry::{Rect, Size};
use crate::input::{InputEvent, InputOutcome, InputState, Key};
use crate::pixel::{Color, FrameBuffer};
use crate::protocol::{
    ActionKind, Message, Role, UiAction, UiItem, UiState, INPUT_PADDING,
};
use crate::scene::{Node, Scene};
use crate::text::text_size;

#[cfg(feature = "gpu")]
use crate::gpu::GpuRenderer;

/// One engine host: the retained scene plus its rendered frame.
pub struct Host {
    scene: Scene,
    frame: FrameBuffer,
    width: u32,
    height: u32,
    frames: u64,
    input: InputState,
    revision: u64,
    pending_actions: VecDeque<UiAction>,
    state: Option<UiState>,
    focused_id: Option<String>,
    focusables: Vec<String>,
    preedit: String,
    #[cfg(feature = "gpu")]
    gpu: Option<GpuRenderer>,
    #[cfg(feature = "gpu")]
    gpu_checked: bool,
}

impl Host {
    pub fn new(width: u32, height: u32) -> Host {
        Host {
            scene: Scene::new(),
            frame: FrameBuffer::new(width, height),
            width,
            height,
            frames: 0,
            input: InputState::default(),
            revision: 0,
            pending_actions: VecDeque::new(),
            state: None,
            focused_id: None,
            focusables: Vec::new(),
            preedit: String::new(),
            #[cfg(feature = "gpu")]
            gpu: None,
            #[cfg(feature = "gpu")]
            gpu_checked: false,
        }
    }

    pub fn scene(&self) -> &Scene {
        &self.scene
    }

    pub fn scene_mut(&mut self) -> &mut Scene {
        &mut self.scene
    }

    pub fn width(&self) -> u32 {
        self.width
    }

    pub fn height(&self) -> u32 {
        self.height
    }

    pub fn size(&self) -> Size {
        Size {
            width: self.width as i32,
            height: self.height as i32,
        }
    }

    pub fn frame(&self) -> &FrameBuffer {
        &self.frame
    }

    /// Count of frames the host has actually painted (not idle polls).
    pub fn frame_count(&self) -> u64 {
        self.frames
    }

    /// True when the scene has damage waiting for `render()`.
    pub fn needs_frame(&self) -> bool {
        self.scene.needs_frame()
    }

    pub fn input_state(&self) -> &InputState {
        &self.input
    }

    pub fn revision(&self) -> u64 {
        self.revision
    }

    /// The stable item id the keyboard focus is on, if any.
    pub fn focused_id(&self) -> Option<&str> {
        self.focused_id.as_deref()
    }

    /// The local IME composition text shown in the focused input.
    pub fn preedit(&self) -> &str {
        &self.preedit
    }

    /// True when the focused item is an input field (enable the platform IME).
    pub fn ime_active(&self) -> bool {
        self.focused_item()
            .map(|item| item.role == Role::Input)
            .unwrap_or(false)
    }

    fn focused_item(&self) -> Option<&UiItem> {
        let id = self.focused_id.as_deref()?;
        self.state
            .as_ref()?
            .items
            .iter()
            .find(|item| item.id == id)
    }

    fn item_role(&self, id: Option<&str>) -> Option<Role> {
        let id = id?;
        self.state
            .as_ref()?
            .items
            .iter()
            .find(|item| item.id == id)
            .map(|item| item.role)
    }

    fn sync_focused_node(&mut self) {
        let target = self.focused_id.clone();
        let found = match target.as_deref() {
            Some(item_id) => self
                .scene
                .nodes()
                .filter(|(_, node)| node.item_id.as_deref() == Some(item_id))
                .map(|(id, _)| id)
                .last(),
            None => None,
        };
        self.input.focused = found;
    }

    fn rebuild_scene(&mut self) {
        if self.state.is_none() {
            return;
        }
        let extras = {
            let state = self.state.as_ref().unwrap();
            state.apply_to(&mut self.scene);
            let mut extras: Vec<Node> = Vec::new();
            if let Some(id) = self.focused_id.as_deref() {
                if let Some(item) = state.items.iter().find(|item| item.id == id) {
                    if item.role.focusable() {
                        add_focus_ring(&mut extras, item);
                    }
                    if item.role == Role::Input {
                        add_input_decorations(&mut extras, item, &self.preedit);
                    }
                }
            }
            extras
        };
        for node in extras {
            self.scene.insert(node);
        }
        self.sync_focused_node();
    }

    fn focused_target(&self, outcome: &InputOutcome) -> String {
        if let Some(id) = self.focused_id.as_deref() {
            return id.to_string();
        }
        outcome
            .focused
            .and_then(|id| self.scene.node(id))
            .and_then(|node| node.item_id.clone())
            .unwrap_or_default()
    }

    fn list_under_pointer(&self) -> Option<String> {
        let state = self.state.as_ref()?;
        let point = self.input.pointer;
        state
            .items
            .iter()
            .rev()
            .find(|item| item.role == Role::List && item.rect.contains(point.x, point.y))
            .map(|item| item.id.clone())
    }

    fn cycle_focus(&mut self, backward: bool) {
        if self.focusables.is_empty() {
            return;
        }
        let current = self
            .focused_id
            .as_deref()
            .and_then(|id| self.focusables.iter().position(|other| other == id));
        let len = self.focusables.len();
        let next = match (current, backward) {
            (Some(index), false) => (index + 1) % len,
            (Some(index), true) => (index + len - 1) % len,
            (None, false) => 0,
            (None, true) => len - 1,
        };
        self.focused_id = Some(self.focusables[next].clone());
        self.preedit.clear();
        self.rebuild_scene();
    }

    /// Replace the scene with one Manager state snapshot.
    pub fn set_state(&mut self, state: &UiState) {
        self.revision = state.revision;
        self.state = Some(state.clone());
        self.focusables = state
            .items
            .iter()
            .filter(|item| item.role.focusable())
            .map(|item| item.id.clone())
            .collect();
        if let Some(requested) = state
            .items
            .iter()
            .find(|item| item.focused)
            .map(|item| item.id.clone())
        {
            self.focused_id = Some(requested);
        } else if let Some(current) = self.focused_id.as_deref() {
            if !state.items.iter().any(|item| item.id == current) {
                self.focused_id = None;
            }
        }
        let focused_is_input = self
            .focused_item()
            .map(|item| item.role == Role::Input)
            .unwrap_or(false);
        if !focused_is_input {
            self.preedit.clear();
        }
        self.input.hover = None;
        self.input.pressed = None;
        self.pending_actions.clear();
        self.rebuild_scene();
    }

    /// Apply a parsed protocol message; only `State` is valid from the Manager.
    pub fn apply_message(&mut self, message: &Message) -> Result<(), String> {
        match message {
            Message::State(state) => {
                self.set_state(state);
                Ok(())
            }
            _ => Err("the host expects a state message".into()),
        }
    }

    /// Route one input event through hit-testing and turn a click/key/text/
    /// scroll on a state item into a pending Manager action.
    pub fn input(&mut self, event: InputEvent) -> InputOutcome {
        let (axis, preedit_event, tab, shift) = match &event {
            InputEvent::PointerAxis { dx, dy, .. } => (Some((*dx, *dy)), None, false, false),
            InputEvent::Preedit { text } => (None, Some(text.clone()), false, false),
            InputEvent::Key {
                key: Key::Tab,
                pressed: true,
                modifiers,
            } => (None, None, true, modifiers.shift),
            _ => (None, None, false, false),
        };
        let outcome = self.input.handle(&self.scene, event);
        if let Some(text) = preedit_event {
            if self
                .focused_item()
                .map(|item| item.role == Role::Input)
                .unwrap_or(false)
            {
                self.preedit = text;
                self.rebuild_scene();
            }
            let mut out = outcome;
            out.text = None;
            return out;
        }
        if tab {
            if self.state.is_some() && !self.focusables.is_empty() {
                self.cycle_focus(shift);
            }
            let mut out = outcome;
            out.key = None;
            out.focused = self.input.focused;
            return out;
        }
        let mut outcome = outcome;
        let clicked_info = outcome.clicked.and_then(|node_id| {
            self.scene
                .node(node_id)
                .map(|node| (node.item_id.clone(), node.action.clone()))
        });
        if let Some((item_id, action)) = clicked_info {
            let role = item_id.as_deref().and_then(|id| self.item_role(Some(id)));
            if let Some(id) = item_id.clone() {
                if self.focused_id.as_deref() != Some(id.as_str()) {
                    self.focused_id = Some(id);
                    if role != Some(Role::Input) {
                        self.preedit.clear();
                    }
                    if self.state.is_some() {
                        self.rebuild_scene();
                    }
                }
            } else if self.focused_id.is_some() {
                self.focused_id = None;
                self.preedit.clear();
                if self.state.is_some() {
                    self.rebuild_scene();
                }
            }
            if let Some(action) = action {
                if role != Some(Role::Input) && role != Some(Role::List) {
                    let target = item_id.unwrap_or_else(|| action.clone());
                    self.pending_actions
                        .push_back(UiAction::press(self.revision, &target, &action));
                }
            }
        }
        let target = self.focused_target(&outcome);
        let role = self.item_role(self.focused_id.as_deref());
        if let Some(key) = outcome.key.clone() {
            if role == Some(Role::Input) {
                match key {
                    Key::Character(ch) => self.pending_actions.push_back(UiAction {
                        revision: self.revision,
                        kind: ActionKind::Text,
                        target: target.clone(),
                        value: Some(ch.to_string()),
                    }),
                    Key::Space => self.pending_actions.push_back(UiAction {
                        revision: self.revision,
                        kind: ActionKind::Text,
                        target: target.clone(),
                        value: Some(" ".into()),
                    }),
                    other => self.pending_actions.push_back(UiAction {
                        revision: self.revision,
                        kind: ActionKind::Key,
                        target: target.clone(),
                        value: Some(other.name()),
                    }),
                }
            } else {
                self.pending_actions.push_back(UiAction {
                    revision: self.revision,
                    kind: ActionKind::Key,
                    target: target.clone(),
                    value: Some(key.name()),
                });
            }
        }
        if let Some(text) = outcome.text.clone() {
            self.pending_actions.push_back(UiAction {
                revision: self.revision,
                kind: ActionKind::Text,
                target: target.clone(),
                value: Some(text),
            });
            if role == Some(Role::Input) && !self.preedit.is_empty() {
                self.preedit.clear();
                if self.state.is_some() {
                    self.rebuild_scene();
                }
            }
        }
        if let Some((dx, dy)) = axis {
            if dy != 0 {
                if let Some(list_id) = self.list_under_pointer() {
                    self.pending_actions.push_back(UiAction {
                        revision: self.revision,
                        kind: ActionKind::Scroll,
                        target: list_id,
                        value: Some(dy.to_string()),
                    });
                }
            }
            let _ = dx;
        }
        outcome.focused = self.input.focused;
        outcome
    }

    /// Take the next Manager action produced by input, if any.
    pub fn take_action(&mut self) -> Option<UiAction> {
        self.pending_actions.pop_front()
    }

    /// Take every queued Manager action in order.
    pub fn take_actions(&mut self) -> Vec<UiAction> {
        self.pending_actions.drain(..).collect()
    }

    /// Resize the target and request a full redraw; false when unchanged.
    pub fn resize(&mut self, width: u32, height: u32) -> bool {
        if width == 0 || height == 0 || (width == self.width && height == self.height) {
            return false;
        }
        self.width = width;
        self.height = height;
        self.frame = FrameBuffer::new(width, height);
        #[cfg(feature = "gpu")]
        {
            self.gpu = None;
            self.gpu_checked = false;
        }
        self.scene
            .invalidate(Rect::new(0, 0, width as i32, height as i32));
        true
    }

    /// Render one frame if the scene changed, returning its damage rectangle.
    ///
    /// `None` means the scene is idle and the presenter must not commit a frame.
    pub fn render(&mut self) -> Option<Rect> {
        let damage = self.scene.take_damage()?;
        self.paint(damage);
        self.frames += 1;
        Some(damage)
    }

    fn paint(&mut self, damage: Rect) {
        #[cfg(feature = "gpu")]
        {
            if !self.gpu_checked {
                self.gpu_checked = true;
                self.gpu = GpuRenderer::new(self.width, self.height);
            }
            let painted = match self.gpu.as_mut() {
                Some(gpu) => gpu.paint_into(&self.scene, &mut self.frame),
                None => false,
            };
            if painted {
                return;
            }
            self.gpu = None;
        }
        self.scene.paint_damage(&mut self.frame, damage);
    }
}

fn add_focus_ring(extras: &mut Vec<Node>, item: &UiItem) {
    let r = item.rect;
    let pad = 2;
    let thick = 2;
    let color = Color::rgba(77, 163, 255, 255);
    let ring = [
        Rect::new(r.x - pad, r.y - pad, r.width + pad * 2, thick),
        Rect::new(
            r.x - pad,
            r.bottom() + pad - thick,
            r.width + pad * 2,
            thick,
        ),
        Rect::new(r.x - pad, r.y - pad, thick, r.height + pad * 2),
        Rect::new(
            r.right() + pad - thick,
            r.y - pad,
            thick,
            r.height + pad * 2,
        ),
    ];
    for rect in ring {
        extras.push(Node::fill(rect, color).with_item_id(&item.id));
    }
}

fn add_input_decorations(extras: &mut Vec<Node>, item: &UiItem, preedit: &str) {
    let scale = item.scale.max(1);
    let bounds = item.input_text_bounds();
    let clip = item.input_clip();
    let (value_w, _) = text_size(&item.text, scale);
    let (preedit_w, _) = text_size(preedit, scale);
    let x = bounds.x + value_w;
    if !preedit.is_empty() {
        let width = (item.rect.right() - x).max(1);
        let mut node = Node::text(
            Rect::new(x, bounds.y, width, bounds.height),
            preedit,
            item.text_color,
            scale,
        )
        .with_item_id(&item.id);
        node.clip = Some(clip);
        extras.push(node);
        let underline_w = preedit_w.min(width).max(1);
        let mut line = Node::fill(
            Rect::new(x, bounds.y + bounds.height, underline_w, 1),
            item.text_color,
        )
        .with_item_id(&item.id);
        line.clip = Some(clip);
        extras.push(line);
    }
    let caret_x = (x + preedit_w)
        .min(item.rect.right() - INPUT_PADDING - 1)
        .max(bounds.x);
    let mut caret = Node::fill(
        Rect::new(caret_x, bounds.y, 2, bounds.height),
        item.text_color,
    )
    .with_item_id(&item.id);
    caret.clip = Some(clip);
    extras.push(caret);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pixel::Color;
    use crate::scene::Node;

    #[test]
    fn host_renders_only_changed_frames() {
        let mut host = Host::new(16, 12);
        assert!(!host.needs_frame());
        assert_eq!(host.render(), None, "a fresh host is idle");

        let id = host
            .scene_mut()
            .insert(Node::fill(Rect::new(2, 2, 4, 4), Color::RED));
        assert!(host.needs_frame());
        assert_eq!(host.render(), Some(Rect::new(2, 2, 4, 4)));
        assert_eq!(host.frame_count(), 1);
        assert_eq!(host.frame().pixel(2, 2), Color::RED);
        assert_eq!(host.frame().pixel(8, 8), Color::TRANSPARENT);
        assert!(!host.needs_frame());
        assert_eq!(host.render(), None, "an idle host produces no frame");
        assert_eq!(host.frame_count(), 1);

        host.scene_mut()
            .replace(id, Node::fill(Rect::new(6, 4, 4, 4), Color::WHITE));
        assert_eq!(host.render(), Some(Rect::new(2, 2, 8, 6)));
        assert_eq!(host.frame_count(), 2);
        assert_eq!(host.frame().pixel(2, 2), Color::TRANSPARENT);
        assert_eq!(host.frame().pixel(6, 4), Color::WHITE);
    }

    #[test]
    fn resizing_rebuilds_the_target_and_requests_a_full_frame() {
        let mut host = Host::new(8, 8);
        host.scene_mut()
            .insert(Node::fill(Rect::new(1, 1, 2, 2), Color::RED));
        assert!(host.render().is_some());

        assert!(!host.resize(8, 8), "unchanged size is a no-op");
        assert!(!host.resize(0, 4), "zero dimensions are refused");
        assert!(host.resize(20, 10));
        assert_eq!((host.width(), host.height()), (20, 10));
        assert_eq!(host.frame().width(), 20);
        assert_eq!(host.frame().height(), 10);
        assert_eq!(
            host.render(),
            Some(Rect::new(0, 0, 20, 10)),
            "resize damages the whole new target"
        );
        assert_eq!(host.frame().pixel(1, 1), Color::RED);
        assert_eq!(host.frame().pixel(19, 9), Color::TRANSPARENT);
        assert_eq!(host.render(), None);
    }

    #[cfg(feature = "gpu")]
    #[test]
    fn host_paints_through_gpu_when_an_adapter_is_available() {
        let mut host = Host::new(16, 16);
        host.scene_mut()
            .insert(Node::fill(Rect::new(2, 2, 4, 4), Color::RED));
        assert!(host.render().is_some());
        assert_eq!(host.frame().pixel(2, 2), Color::RED);
        assert_eq!(host.frame().pixel(8, 8), Color::TRANSPARENT);
    }

    #[test]
    fn host_applies_state_and_turns_clicks_into_actions() {
        use crate::input::PointerButton;
        use crate::protocol::UiItem;

        let state = UiState {
            app: "clock".into(),
            title: "Clock".into(),
            revision: 4,
            items: vec![
                UiItem::panel("bg", Rect::new(0, 0, 120, 60), Color::BLACK),
                UiItem::text(
                    "time",
                    Rect::new(8, 8, 60, 16),
                    "12:00",
                    Color::WHITE,
                    1,
                ),
                UiItem::button(
                    "snooze",
                    Rect::new(10, 30, 60, 20),
                    "Snooze",
                    Color::WHITE,
                    Color::BLACK,
                    "clock.snooze",
                ),
            ],
        };
        let mut host = Host::new(120, 60);
        let message = Message::State(state.clone());
        assert_eq!(
            Message::parse_line(&message.to_line()).unwrap(),
            message
        );
        host.apply_message(&message).unwrap();
        assert_eq!(host.revision(), 4);
        assert!(host.render().is_some());
        assert_eq!(host.frame().pixel(0, 0), Color::BLACK);

        host.input(InputEvent::pointer_button(
            20,
            40,
            PointerButton::Left,
            true,
        ));
        host.input(InputEvent::pointer_button(
            20,
            40,
            PointerButton::Left,
            false,
        ));
        let action = host.take_action().expect("click produced an action");
        assert_eq!(action.kind, ActionKind::Press);
        assert_eq!(action.target, "snooze");
        assert_eq!(action.value.as_deref(), Some("clock.snooze"));
        assert_eq!(
            action.to_json().to_line(),
            Message::Action(action).to_line()
        );
    }

    #[test]
    fn host_reports_key_and_text_actions_with_the_focused_item() {
        use crate::input::{Key, Modifiers};
        use crate::protocol::UiItem;

        let state = UiState {
            app: "note".into(),
            title: "Note".into(),
            revision: 2,
            items: vec![UiItem::text(
                "field",
                Rect::new(0, 0, 80, 20),
                "",
                Color::WHITE,
                1,
            )],
        };
        let mut host = Host::new(80, 20);
        host.set_state(&state);
        host.input(InputEvent::pointer_button(
            5,
            5,
            crate::input::PointerButton::Left,
            true,
        ));
        host.input(InputEvent::pointer_button(
            5,
            5,
            crate::input::PointerButton::Left,
            false,
        ));
        host.take_action();
        host.input(InputEvent::Key {
            key: Key::Character('a'),
            pressed: true,
            modifiers: Modifiers::default(),
        });
        let key = host.take_action().expect("key action");
        assert_eq!(key.kind, ActionKind::Key);
        assert_eq!(key.target, "field");
        assert_eq!(key.value.as_deref(), Some("a"));
        host.input(InputEvent::Text {
            text: "hello".into(),
        });
        let text = host.take_action().expect("text action");
        assert_eq!(text.kind, ActionKind::Text);
        assert_eq!(text.target, "field");
        assert_eq!(text.value.as_deref(), Some("hello"));
    }

    fn widget_state(text: &str) -> UiState {
        use crate::protocol::UiItem;
        let mut input = UiItem::input(
            "name",
            Rect::new(4, 4, 80, 20),
            text,
            Color::BLACK,
            Color::WHITE,
            1,
        );
        input.placeholder = "Type a name".into();
        UiState {
            app: "widgets".into(),
            title: "Widgets".into(),
            revision: 1,
            items: vec![
                UiItem::panel("bg", Rect::new(0, 0, 120, 90), Color::BLACK),
                input,
                UiItem::list("rows", Rect::new(4, 28, 110, 40), Color::BLACK, 0, 80),
                UiItem::button(
                    "go",
                    Rect::new(4, 70, 40, 16),
                    "Go",
                    Color::WHITE,
                    Color::BLACK,
                    "widgets.go",
                ),
            ],
        }
    }

    #[test]
    fn host_focus_survives_state_updates_and_drives_input_actions() {
        use crate::input::{Key, Modifiers};

        let mut host = Host::new(120, 90);
        host.set_state(&widget_state(""));
        assert!(!host.ime_active(), "nothing is focused at first");
        host.input(InputEvent::pointer_button(
            10,
            10,
            crate::input::PointerButton::Left,
            true,
        ));
        host.input(InputEvent::pointer_button(
            10,
            10,
            crate::input::PointerButton::Left,
            false,
        ));
        assert_eq!(host.focused_id(), Some("name"));
        assert!(host.ime_active());
        assert!(
            host.take_actions().is_empty(),
            "pressing an input focuses it without submitting"
        );

        host.input(InputEvent::Text {
            text: "hi".into(),
        });
        let text = host.take_action().expect("text action");
        assert_eq!((text.kind, text.target.as_str()), (ActionKind::Text, "name"));
        assert_eq!(text.value.as_deref(), Some("hi"));

        host.set_state(&widget_state("hi"));
        assert_eq!(host.focused_id(), Some("name"), "focus survives a state update");
        host.input(InputEvent::Key {
            key: Key::Character('a'),
            pressed: true,
            modifiers: Modifiers::default(),
        });
        let key = host.take_action().expect("character becomes text");
        assert_eq!(key.kind, ActionKind::Text);
        assert_eq!(key.value.as_deref(), Some("a"));
        host.input(InputEvent::Key {
            key: Key::Space,
            pressed: true,
            modifiers: Modifiers::default(),
        });
        let space = host.take_action().expect("space becomes text");
        assert_eq!((space.kind, space.value.as_deref()), (ActionKind::Text, Some(" ")));
        host.input(InputEvent::Key {
            key: Key::Backspace,
            pressed: true,
            modifiers: Modifiers::default(),
        });
        let backspace = host.take_action().expect("control keys stay key actions");
        assert_eq!(backspace.kind, ActionKind::Key);
        assert_eq!(backspace.value.as_deref(), Some("Backspace"));

        host.input(InputEvent::Key {
            key: Key::Tab,
            pressed: true,
            modifiers: Modifiers::default(),
        });
        assert_eq!(host.focused_id(), Some("rows"));
        assert!(host.take_actions().is_empty(), "tab is local focus navigation");
        host.input(InputEvent::Key {
            key: Key::Tab,
            pressed: true,
            modifiers: Modifiers {
                shift: true,
                ..Modifiers::default()
            },
        });
        assert_eq!(host.focused_id(), Some("name"));
    }

    #[test]
    fn host_preedit_is_local_and_commit_clears_it() {
        let mut host = Host::new(120, 90);
        host.set_state(&widget_state(""));
        host.input(InputEvent::pointer_button(
            10,
            10,
            crate::input::PointerButton::Left,
            true,
        ));
        host.input(InputEvent::pointer_button(
            10,
            10,
            crate::input::PointerButton::Left,
            false,
        ));
        host.input(InputEvent::Preedit {
            text: "ka".into(),
        });
        assert_eq!(host.preedit(), "ka");
        assert!(host.take_actions().is_empty(), "preedit is not committed");
        assert!(host.render().is_some(), "preedit repainted the field");
        host.input(InputEvent::Text {
            text: "か".into(),
        });
        let commit = host.take_action().expect("commit action");
        assert_eq!(commit.kind, ActionKind::Text);
        assert_eq!(commit.value.as_deref(), Some("か"));
        assert_eq!(host.preedit(), "", "a commit clears the composition");
    }

    #[test]
    fn host_wheel_over_a_list_emits_a_scroll_action() {
        let mut host = Host::new(120, 90);
        host.set_state(&widget_state(""));
        host.input(InputEvent::PointerAxis {
            x: 20,
            y: 40,
            dx: 0,
            dy: 24,
        });
        let action = host.take_action().expect("scroll action");
        assert_eq!(action.kind, ActionKind::Scroll);
        assert_eq!(action.target, "rows");
        assert_eq!(action.value.as_deref(), Some("24"));
    }

    #[test]
    fn host_accepts_a_manager_focus_hint() {
        let mut state = widget_state("");
        state.items[1].focused = true;
        let mut host = Host::new(120, 90);
        host.set_state(&state);
        assert_eq!(host.focused_id(), Some("name"));
        assert!(host.ime_active());
    }

    #[test]
    fn host_draws_a_focus_ring_on_a_focused_control() {
        let mut host = Host::new(120, 90);
        host.set_state(&widget_state(""));
        host.input(InputEvent::pointer_button(
            10,
            74,
            crate::input::PointerButton::Left,
            true,
        ));
        host.input(InputEvent::pointer_button(
            10,
            74,
            crate::input::PointerButton::Left,
            false,
        ));
        assert_eq!(host.focused_id(), Some("go"));
        assert!(host.render().is_some());
        assert_eq!(host.frame().pixel(4, 68), Color::rgba(77, 163, 255, 255));
    }
}
