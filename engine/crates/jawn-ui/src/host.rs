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
use crate::input::{InputEvent, InputOutcome, InputState};
use crate::pixel::FrameBuffer;
use crate::protocol::{ActionKind, Message, UiAction, UiState};
use crate::scene::Scene;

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

    /// Replace the scene with one Manager state snapshot.
    pub fn set_state(&mut self, state: &UiState) {
        self.revision = state.revision;
        state.apply_to(&mut self.scene);
        self.input.hover = None;
        self.input.pressed = None;
        self.input.focused = None;
        self.pending_actions.clear();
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

    /// Route one input event through hit-testing and turn a click/key/text on a
    /// state item into a pending Manager action.
    pub fn input(&mut self, event: InputEvent) -> InputOutcome {
        let outcome = self.input.handle(&self.scene, event);
        if let Some(clicked) = outcome.clicked {
            if let Some(node) = self.scene.node(clicked) {
                if let Some(action) = node.action.clone() {
                    let target = node
                        .item_id
                        .clone()
                        .unwrap_or_else(|| action.clone());
                    self.pending_actions
                        .push_back(UiAction::press(self.revision, &target, &action));
                }
            }
        }
        if let Some(key) = &outcome.key {
            let target = outcome
                .focused
                .and_then(|id| self.scene.node(id))
                .and_then(|node| node.item_id.clone())
                .unwrap_or_default();
            self.pending_actions.push_back(UiAction {
                revision: self.revision,
                kind: ActionKind::Key,
                target,
                value: Some(key.name()),
            });
        }
        if let Some(text) = &outcome.text {
            let target = outcome
                .focused
                .and_then(|id| self.scene.node(id))
                .and_then(|node| node.item_id.clone())
                .unwrap_or_default();
            self.pending_actions.push_back(UiAction {
                revision: self.revision,
                kind: ActionKind::Text,
                target,
                value: Some(text.clone()),
            });
        }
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
}
