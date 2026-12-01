//! The platform-neutral half of injection: turn an ordered batch into the
//! exact key and button transitions, and remember only what this session is
//! holding so `release` cannot let go of the local person's key.
//!
//! The Windows layer maps each `Action` to `SendInput`; a test can assert the
//! plan here without a Windows host.

use crate::keys::{Combination, KeyCode, parse_key_spec};
use crate::protocol::{Button, InputEvent};

/// What the clipboard dispatcher needs from a platform injector. The plan is
/// `SessionInput`; this is the send/release boundary, so tests can record it.
pub trait InputSink {
    fn apply(&mut self, event: &InputEvent);
    fn release(&mut self);
}

#[derive(Debug, Clone, PartialEq)]
pub enum Action {
    MoveAbs { x: f64, y: f64 },
    MoveRel { dx: f64, dy: f64 },
    Button { b: Button, down: bool },
    Wheel { dy: f64, dx: f64 },
    KeyDown(KeyCode),
    KeyUp(KeyCode),
    Text(String),
}

/// The keys and buttons this session put down and has not lifted. Nothing else
/// is ever released by `release`.
#[derive(Debug, Default)]
pub struct SessionInput {
    held_keys: Vec<KeyCode>,
    held_buttons: Vec<Button>,
}

impl SessionInput {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn held_keys(&self) -> &[KeyCode] {
        &self.held_keys
    }

    pub fn held_buttons(&self) -> &[Button] {
        &self.held_buttons
    }

    pub fn apply(&mut self, event: &InputEvent) -> Vec<Action> {
        match event {
            InputEvent::Move { x, y } => vec![Action::MoveAbs { x: *x, y: *y }],
            InputEvent::MoveRel { dx, dy } => vec![Action::MoveRel { dx: *dx, dy: *dy }],
            InputEvent::Button { b, d } => {
                let down = d.0;
                if down {
                    if !self.held_buttons.contains(b) {
                        self.held_buttons.push(*b);
                    }
                } else {
                    self.held_buttons.retain(|held| held != b);
                }
                vec![Action::Button { b: *b, down }]
            }
            InputEvent::Wheel { dy, dx } => {
                if *dy == 0.0 && *dx == 0.0 {
                    Vec::new()
                } else {
                    vec![Action::Wheel { dy: *dy, dx: *dx }]
                }
            }
            InputEvent::Key { k, d } => self.key(k, d.map(bool::from)),
            InputEvent::Type { s } => vec![Action::Text(s.clone())],
            InputEvent::Release => self.release_all(),
            // Clipboard is a later slice; the caller answers these, and the
            // plan is deliberately empty so it cannot inject anything.
            InputEvent::ClipboardGet
            | InputEvent::ClipboardSet { .. }
            | InputEvent::Paste { .. } => Vec::new(),
        }
    }

    /// Lift everything this session holds, newest first, and nothing else.
    pub fn release_all(&mut self) -> Vec<Action> {
        let mut actions = Vec::new();
        for key in self.held_keys.drain(..).rev() {
            actions.push(Action::KeyUp(key));
        }
        for button in self.held_buttons.drain(..).rev() {
            actions.push(Action::Button {
                b: button,
                down: false,
            });
        }
        actions
    }

    fn key(&mut self, spec: &str, down: Option<bool>) -> Vec<Action> {
        let Some(combo) = parse_key_spec(spec) else {
            return Vec::new();
        };
        match down {
            Some(true) => self.press(&combo),
            Some(false) => self.lift(&combo),
            None => self.tap(&combo),
        }
    }

    fn press(&mut self, combo: &Combination) -> Vec<Action> {
        let mut actions = Vec::new();
        for modifier in &combo.modifiers {
            let key = modifier.key();
            if self.held_keys.contains(&key) {
                continue;
            }
            self.held_keys.push(key);
            actions.push(Action::KeyDown(key));
        }
        self.hold(combo.key);
        actions.push(Action::KeyDown(combo.key));
        actions
    }

    fn lift(&mut self, combo: &Combination) -> Vec<Action> {
        let mut actions = Vec::new();
        if self.forget(combo.key) {
            actions.push(Action::KeyUp(combo.key));
        }
        for modifier in combo.modifiers.iter().rev() {
            let key = modifier.key();
            if self.forget(key) {
                actions.push(Action::KeyUp(key));
            }
        }
        actions
    }

    fn tap(&mut self, combo: &Combination) -> Vec<Action> {
        // A key the session already holds belongs to that hold; a tap must not
        // lift it (and a hostile sender must not make it look released).
        if self.held_keys.contains(&combo.key) {
            return Vec::new();
        }
        let mut actions = Vec::new();
        let mut pressed = Vec::new();
        for modifier in &combo.modifiers {
            let key = modifier.key();
            // A modifier the session already holds belongs to that hold; a tap
            // must not lift it at the end (the browser avoids this too).
            if self.held_keys.contains(&key) {
                continue;
            }
            actions.push(Action::KeyDown(key));
            pressed.push(key);
        }
        actions.push(Action::KeyDown(combo.key));
        actions.push(Action::KeyUp(combo.key));
        for key in pressed.into_iter().rev() {
            actions.push(Action::KeyUp(key));
        }
        actions
    }

    fn hold(&mut self, key: KeyCode) {
        if !self.held_keys.contains(&key) {
            self.held_keys.push(key);
        }
    }

    /// Remove one hold; true when it was there to lift.
    fn forget(&mut self, key: KeyCode) -> bool {
        if let Some(index) = self.held_keys.iter().position(|held| *held == key) {
            self.held_keys.remove(index);
            true
        } else {
            false
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::keys::{Modifier, key_code};
    use crate::protocol::Flag;

    fn key_down(name: &str) -> Action {
        Action::KeyDown(key_code(name).expect("known key"))
    }

    fn key_up(name: &str) -> Action {
        Action::KeyUp(key_code(name).expect("known key"))
    }

    fn key_event(k: &str, d: Option<bool>) -> InputEvent {
        InputEvent::Key {
            k: k.to_string(),
            d: d.map(Flag),
        }
    }

    #[test]
    fn a_plain_key_taps_and_holds_nothing() {
        let mut input = SessionInput::new();
        let actions = input.apply(&key_event("a", None));
        assert_eq!(actions, vec![key_down("a"), key_up("a")]);
        assert!(input.held_keys().is_empty());
    }

    #[test]
    fn a_combination_presses_modifiers_around_its_key() {
        let mut input = SessionInput::new();
        let actions = input.apply(&key_event("ctrl+v", None));
        assert_eq!(
            actions,
            vec![
                key_down("Control_L"),
                key_down("v"),
                key_up("v"),
                key_up("Control_L")
            ]
        );
        assert!(input.held_keys().is_empty());
    }

    #[test]
    fn a_tap_does_not_lift_a_modifier_the_session_already_holds() {
        let mut input = SessionInput::new();
        input.apply(&key_event("Shift_L", Some(true)));
        let actions = input.apply(&key_event("shift+a", None));
        assert_eq!(actions, vec![key_down("a"), key_up("a")]);
        assert_eq!(input.held_keys(), &[Modifier::Shift.key()]);
    }

    #[test]
    fn a_held_key_is_released_by_release_and_nothing_else() {
        let mut input = SessionInput::new();
        input.apply(&key_event("Control_L", Some(true)));
        let actions = input.apply(&InputEvent::Release);
        assert_eq!(actions, vec![key_up("Control_L")]);
        assert!(input.held_keys().is_empty());
    }

    #[test]
    fn release_lifts_only_the_sessions_buttons() {
        let mut input = SessionInput::new();
        input.apply(&InputEvent::Button {
            b: Button::Left,
            d: Flag(true),
        });
        let actions = input.apply(&InputEvent::Release);
        assert_eq!(
            actions,
            vec![Action::Button {
                b: Button::Left,
                down: false
            }]
        );
        assert!(input.held_buttons().is_empty());
    }

    #[test]
    fn a_button_up_is_not_tracked_as_held() {
        let mut input = SessionInput::new();
        let actions = input.apply(&InputEvent::Button {
            b: Button::Right,
            d: Flag(false),
        });
        assert_eq!(
            actions,
            vec![Action::Button {
                b: Button::Right,
                down: false
            }]
        );
        assert!(input.held_buttons().is_empty());
    }

    #[test]
    fn key_up_for_a_key_never_pressed_does_not_emit() {
        let mut input = SessionInput::new();
        assert!(input.apply(&key_event("a", Some(false))).is_empty());
    }

    #[test]
    fn a_tap_does_not_lift_a_key_the_session_holds() {
        let mut input = SessionInput::new();
        input.apply(&key_event("a", Some(true)));
        assert!(input.apply(&key_event("a", None)).is_empty());
        assert_eq!(input.held_keys(), &[key_code("a").expect("a")]);
    }

    #[test]
    fn clipboard_events_plan_nothing() {
        let mut input = SessionInput::new();
        assert!(input.apply(&InputEvent::ClipboardGet).is_empty());
        assert!(
            input
                .apply(&InputEvent::ClipboardSet {
                    kind: crate::protocol::ClipboardKind::Text,
                    s: Some("hello".into()),
                    data: None,
                    mime: None,
                })
                .is_empty()
        );
    }
}
