//! Pure input events, modifier state and scene hit-testing.
//!
//! Platform adapters (Wayland seat events, Android JNI later) translate their
//! native events into these values; the host applies them to a scene and maps a
//! click on a node with `action` metadata into a Manager protocol action.

use crate::geometry::Point;
use crate::scene::{NodeId, Scene};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PointerButton {
    Left,
    Right,
    Middle,
    Other(u32),
}

impl PointerButton {
    /// Map a Linux evdev mouse button code (BTN_LEFT/Right/Middle).
    pub fn from_evdev(code: u32) -> PointerButton {
        match code {
            0x110 => PointerButton::Left,
            0x111 => PointerButton::Right,
            0x112 => PointerButton::Middle,
            other => PointerButton::Other(other),
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Modifiers {
    pub shift: bool,
    pub ctrl: bool,
    pub alt: bool,
    pub logo: bool,
}

impl Modifiers {
    pub fn from_xkb_mask(mask: u32) -> Modifiers {
        Modifiers {
            shift: mask & (1 << 0) != 0,
            ctrl: mask & (1 << 2) != 0,
            alt: mask & (1 << 3) != 0,
            logo: mask & (1 << 6) != 0,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TouchPhase {
    Down,
    Move,
    Up,
    Cancel,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Key {
    Escape,
    Enter,
    Backspace,
    Tab,
    Space,
    Left,
    Right,
    Up,
    Down,
    Home,
    End,
    PageUp,
    PageDown,
    Character(char),
    Unknown(u32),
}

impl Key {
    pub fn name(&self) -> String {
        match self {
            Key::Escape => "Escape".into(),
            Key::Enter => "Enter".into(),
            Key::Backspace => "Backspace".into(),
            Key::Tab => "Tab".into(),
            Key::Space => "Space".into(),
            Key::Left => "Left".into(),
            Key::Right => "Right".into(),
            Key::Up => "Up".into(),
            Key::Down => "Down".into(),
            Key::Home => "Home".into(),
            Key::End => "End".into(),
            Key::PageUp => "PageUp".into(),
            Key::PageDown => "PageDown".into(),
            Key::Character(ch) => ch.to_string(),
            Key::Unknown(code) => format!("Key{code}"),
        }
    }
}

impl InputEvent {
    pub fn pointer_move(x: i32, y: i32) -> InputEvent {
        InputEvent::PointerMove { x, y }
    }

    pub fn pointer_button(
        x: i32,
        y: i32,
        button: PointerButton,
        pressed: bool,
    ) -> InputEvent {
        InputEvent::PointerButton {
            x,
            y,
            button,
            pressed,
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum InputEvent {
    PointerMove {
        x: i32,
        y: i32,
    },
    PointerButton {
        x: i32,
        y: i32,
        button: PointerButton,
        pressed: bool,
    },
    PointerAxis {
        x: i32,
        y: i32,
        dx: i32,
        dy: i32,
    },
    Key {
        key: Key,
        pressed: bool,
        modifiers: Modifiers,
    },
    Text {
        text: String,
    },
    /// IME composition text that is shown locally but not committed yet.
    Preedit {
        text: String,
    },
    Touch {
        id: i32,
        x: i32,
        y: i32,
        phase: TouchPhase,
    },
    Focus {
        focused: bool,
    },
}

/// State the host keeps across input events.
#[derive(Clone, Debug, Default)]
pub struct InputState {
    pub pointer: Point,
    pub modifiers: Modifiers,
    pub hover: Option<NodeId>,
    pub pressed: Option<NodeId>,
    pub focused: Option<NodeId>,
    pub last_key: Option<Key>,
}

/// What one input event produced on the current scene.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct InputOutcome {
    pub hover: Option<NodeId>,
    pub pressed: Option<NodeId>,
    pub clicked: Option<NodeId>,
    pub key: Option<Key>,
    pub text: Option<String>,
    pub focused: Option<NodeId>,
}

impl InputState {
    pub fn handle(&mut self, scene: &Scene, event: InputEvent) -> InputOutcome {
        let mut outcome = InputOutcome::default();
        match event {
            InputEvent::PointerMove { x, y } => {
                self.set_pointer(scene, x, y, &mut outcome);
            }
            InputEvent::PointerButton {
                x,
                y,
                button: _,
                pressed,
            } => {
                self.set_pointer(scene, x, y, &mut outcome);
                if pressed {
                    self.pressed = outcome.hover;
                    self.focused = outcome.hover;
                    outcome.pressed = self.pressed;
                    outcome.focused = self.focused;
                } else {
                    if self.pressed.is_some() && self.pressed == outcome.hover {
                        outcome.clicked = outcome.hover;
                    }
                    self.pressed = None;
                }
            }
            InputEvent::PointerAxis { x, y, .. } => {
                self.set_pointer(scene, x, y, &mut outcome);
            }
            InputEvent::Key {
                key,
                pressed,
                modifiers,
            } => {
                self.modifiers = modifiers;
                if pressed {
                    self.last_key = Some(key);
                    outcome.key = Some(key);
                    outcome.focused = self.focused;
                }
            }
            InputEvent::Text { text } => {
                outcome.text = Some(text);
                outcome.focused = self.focused;
            }
            InputEvent::Preedit { .. } => {
                outcome.focused = self.focused;
            }
            InputEvent::Touch { x, y, phase, .. } => {
                self.set_pointer(scene, x, y, &mut outcome);
                match phase {
                    TouchPhase::Down => {
                        self.pressed = outcome.hover;
                        self.focused = outcome.hover;
                        outcome.pressed = self.pressed;
                        outcome.focused = self.focused;
                    }
                    TouchPhase::Up => {
                        if self.pressed.is_some() && self.pressed == outcome.hover {
                            outcome.clicked = outcome.hover;
                        }
                        self.pressed = None;
                    }
                    TouchPhase::Cancel => {
                        self.pressed = None;
                    }
                    TouchPhase::Move => {}
                }
            }
            InputEvent::Focus { focused } => {
                if !focused {
                    self.pressed = None;
                    self.hover = None;
                    outcome.hover = None;
                }
            }
        }
        outcome
    }

    fn set_pointer(
        &mut self,
        scene: &Scene,
        x: i32,
        y: i32,
        outcome: &mut InputOutcome,
    ) {
        self.pointer = Point { x, y };
        self.hover = scene.hit_test(x, y);
        outcome.hover = self.hover;
    }
}

/// Translate a Linux evdev keycode (US layout) into a key or character.
pub fn key_from_evdev(code: u32, shift: bool) -> Key {
    let letter = |lower: char| {
        if shift {
            Key::Character(lower.to_ascii_uppercase())
        } else {
            Key::Character(lower)
        }
    };
    let pair = |plain: char, shifted: char| {
        Key::Character(if shift { shifted } else { plain })
    };
    match code {
        1 => Key::Escape,
        2 => pair('1', '!'),
        3 => pair('2', '@'),
        4 => pair('3', '#'),
        5 => pair('4', '$'),
        6 => pair('5', '%'),
        7 => pair('6', '^'),
        8 => pair('7', '&'),
        9 => pair('8', '*'),
        10 => pair('9', '('),
        11 => pair('0', ')'),
        12 => pair('-', '_'),
        13 => pair('=', '+'),
        14 => Key::Backspace,
        15 => Key::Tab,
        16 => letter('q'),
        17 => letter('w'),
        18 => letter('e'),
        19 => letter('r'),
        20 => letter('t'),
        21 => letter('y'),
        22 => letter('u'),
        23 => letter('i'),
        24 => letter('o'),
        25 => letter('p'),
        26 => pair('[', '{'),
        27 => pair(']', '}'),
        28 => Key::Enter,
        30 => letter('a'),
        31 => letter('s'),
        32 => letter('d'),
        33 => letter('f'),
        34 => letter('g'),
        35 => letter('h'),
        36 => letter('j'),
        37 => letter('k'),
        38 => letter('l'),
        39 => pair(';', ':'),
        40 => pair('\'', '"'),
        41 => pair('`', '~'),
        43 => pair('\\', '|'),
        44 => letter('z'),
        45 => letter('x'),
        46 => letter('c'),
        47 => letter('v'),
        48 => letter('b'),
        49 => letter('n'),
        50 => letter('m'),
        51 => pair(',', '<'),
        52 => pair('.', '>'),
        53 => pair('/', '?'),
        57 => Key::Space,
        102 => Key::Home,
        103 => Key::Up,
        104 => Key::PageUp,
        105 => Key::Left,
        106 => Key::Right,
        107 => Key::End,
        108 => Key::Down,
        109 => Key::PageDown,
        other => Key::Unknown(other),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::geometry::Rect;
    use crate::pixel::Color;
    use crate::scene::Node;

    #[test]
    fn evdev_maps_letters_digits_and_special_keys() {
        assert_eq!(key_from_evdev(30, false), Key::Character('a'));
        assert_eq!(key_from_evdev(30, true), Key::Character('A'));
        assert_eq!(key_from_evdev(2, true), Key::Character('!'));
        assert_eq!(key_from_evdev(28, false), Key::Enter);
        assert_eq!(key_from_evdev(1, false), Key::Escape);
        assert_eq!(key_from_evdev(999, false), Key::Unknown(999));
        assert_eq!(Key::Enter.name(), "Enter");
        assert_eq!(PointerButton::from_evdev(0x110), PointerButton::Left);
        assert_eq!(PointerButton::from_evdev(0x112), PointerButton::Middle);
        assert_eq!(PointerButton::from_evdev(9), PointerButton::Other(9));
    }

    #[test]
    fn pointer_press_and_release_click_the_topmost_node() {
        let mut scene = Scene::new();
        let back = scene.insert(Node::fill(Rect::new(0, 0, 20, 20), Color::RED));
        let button = scene.insert(Node::fill(Rect::new(4, 4, 8, 8), Color::WHITE));
        let mut input = InputState::default();

        let move_out = input.handle(&scene, InputEvent::pointer_move(18, 18));
        assert_eq!(move_out.hover, Some(back));
        let press = input.handle(
            &scene,
            InputEvent::pointer_button(5, 5, PointerButton::Left, true),
        );
        assert_eq!(press.pressed, Some(button));
        assert_eq!(input.focused, Some(button));
        assert_eq!(input.pressed, Some(button));

        let release = input.handle(
            &scene,
            InputEvent::pointer_button(5, 6, PointerButton::Left, false),
        );
        assert_eq!(release.clicked, Some(button));
        assert_eq!(input.pressed, None);
    }

    #[test]
    fn press_drag_off_does_not_click() {
        let mut scene = Scene::new();
        scene.insert(Node::fill(Rect::new(4, 4, 8, 8), Color::WHITE));
        let mut input = InputState::default();
        input.handle(
            &scene,
            InputEvent::pointer_button(5, 5, PointerButton::Left, true),
        );
        let release = input.handle(
            &scene,
            InputEvent::pointer_button(15, 15, PointerButton::Left, false),
        );
        assert_eq!(release.clicked, None);
    }

    #[test]
    fn keys_and_text_are_reported_and_unfocused_clears_press() {
        let mut scene = Scene::new();
        scene.insert(Node::fill(Rect::new(0, 0, 10, 10), Color::WHITE));
        let mut input = InputState::default();
        let key = input.handle(
            &scene,
            InputEvent::Key {
                key: Key::Character('x'),
                pressed: true,
                modifiers: Modifiers {
                    shift: true,
                    ..Modifiers::default()
                },
            },
        );
        assert_eq!(key.key, Some(Key::Character('x')));
        assert!(input.modifiers.shift);
        let text = input.handle(
            &scene,
            InputEvent::Text {
                text: "hello".into(),
            },
        );
        assert_eq!(text.text.as_deref(), Some("hello"));
        input.handle(&scene, InputEvent::Focus { focused: false });
        assert_eq!(input.pressed, None);
        assert_eq!(input.hover, None);
    }

    #[test]
    fn touch_down_and_up_clicks_like_pointer() {
        let mut scene = Scene::new();
        let button = scene.insert(Node::fill(Rect::new(0, 0, 10, 10), Color::WHITE));
        let mut input = InputState::default();
        input.handle(
            &scene,
            InputEvent::Touch {
                id: 1,
                x: 2,
                y: 2,
                phase: TouchPhase::Down,
            },
        );
        let up = input.handle(
            &scene,
            InputEvent::Touch {
                id: 1,
                x: 3,
                y: 3,
                phase: TouchPhase::Up,
            },
        );
        assert_eq!(up.clicked, Some(button));
    }
}
