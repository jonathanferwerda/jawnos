//! Key specs from the contract, and the set-1 scancode each one names.
//!
//! The table is host-testable data: no Win32 call is needed to know what
//! `ctrl+v` is. `windows::SendInput` only turns a `KeyCode` into an `INPUT`.

/// One physical key: a virtual-key code (for the few keys that must go by VK),
/// the set-1 scancode, and whether the key is an extended (`E0`-prefixed) one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KeyCode {
    pub vk: u16,
    pub scan: u16,
    pub extended: bool,
    /// `Pause` is `E1 1D 45`, which SendInput does not compose from a scancode;
    /// it is injected by virtual key instead.
    pub scancode: bool,
}

impl KeyCode {
    const fn new(vk: u16, scan: u16) -> Self {
        Self {
            vk,
            scan,
            extended: false,
            scancode: true,
        }
    }

    const fn ext(vk: u16, scan: u16) -> Self {
        Self {
            vk,
            scan,
            extended: true,
            scancode: true,
        }
    }

    const fn vk_only(vk: u16) -> Self {
        Self {
            vk,
            scan: 0,
            extended: false,
            scancode: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Modifier {
    Ctrl,
    Alt,
    Shift,
    Super,
}

impl Modifier {
    pub fn name(self) -> &'static str {
        match self {
            Self::Ctrl => "ctrl",
            Self::Alt => "alt",
            Self::Shift => "shift",
            Self::Super => "super",
        }
    }

    /// The left-hand key: a controller's combination means "the modifier",
    /// not a side, and left is what Windows treats as the plain modifier.
    pub fn key(self) -> KeyCode {
        match self {
            Self::Ctrl => KeyCode::new(0x11, 0x1D),
            Self::Alt => KeyCode::new(0x12, 0x38),
            Self::Shift => KeyCode::new(0x10, 0x2A),
            Self::Super => KeyCode::ext(0x5B, 0x5B),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Combination {
    pub modifiers: Vec<Modifier>,
    pub key: KeyCode,
    pub name: String,
}

/// `^[A-Za-z0-9_+]{1,40}$`, without a regex dependency. This is the boundary
/// before a key spec reaches a backend, so it is deliberately strict ASCII.
pub fn valid_key_spec(spec: &str) -> bool {
    let bytes = spec.as_bytes();
    !bytes.is_empty()
        && bytes.len() <= 40
        && bytes
            .iter()
            .all(|byte| byte.is_ascii_alphanumeric() || *byte == b'_' || *byte == b'+')
}

pub fn is_modifier_key(name: &str) -> bool {
    matches!(
        name,
        "Shift_L"
            | "Shift_R"
            | "Control_L"
            | "Control_R"
            | "Alt_L"
            | "Alt_R"
            | "Super_L"
            | "Super_R"
    )
}

/// A name or a `modifier+…+name` combination. `None` means the contract's
/// "unknown names are ignored, never executed".
pub fn parse_key_spec(spec: &str) -> Option<Combination> {
    if !valid_key_spec(spec) {
        return None;
    }
    let mut parts: Vec<&str> = spec.split('+').collect();
    let name = parts.pop()?;
    if name.is_empty() {
        return None;
    }

    let mut modifiers = Vec::new();
    for part in parts {
        let modifier = match part.to_ascii_lowercase().as_str() {
            "ctrl" => Modifier::Ctrl,
            "alt" => Modifier::Alt,
            "shift" => Modifier::Shift,
            "super" => Modifier::Super,
            _ => return None,
        };
        if !modifiers.contains(&modifier) {
            modifiers.push(modifier);
        }
    }

    let key = key_code(name)?;
    // A combination needs a final key that is not itself a modifier; the
    // modifier keys travel alone, with `d`, as held keys.
    if !modifiers.is_empty() && is_modifier_key(name) {
        return None;
    }

    Some(Combination {
        modifiers,
        key,
        name: name.to_string(),
    })
}

/// The contract's names, mapped to set-1 scancodes (and the VK for Pause).
pub fn key_code(name: &str) -> Option<KeyCode> {
    let code = match name {
        "Escape" => KeyCode::new(0x1B, 0x01),
        "Return" => KeyCode::new(0x0D, 0x1C),
        "Tab" => KeyCode::new(0x09, 0x0F),
        "BackSpace" => KeyCode::new(0x08, 0x0E),
        "Delete" => KeyCode::ext(0x2E, 0x53),
        "Insert" => KeyCode::ext(0x2D, 0x52),
        "Home" => KeyCode::ext(0x24, 0x47),
        "End" => KeyCode::ext(0x23, 0x4F),
        "Prior" => KeyCode::ext(0x21, 0x49),
        "Next" => KeyCode::ext(0x22, 0x51),
        "Up" => KeyCode::ext(0x26, 0x48),
        "Down" => KeyCode::ext(0x28, 0x50),
        "Left" => KeyCode::ext(0x25, 0x4B),
        "Right" => KeyCode::ext(0x27, 0x4D),
        "space" => KeyCode::new(0x20, 0x39),
        "Caps_Lock" => KeyCode::new(0x14, 0x3A),
        "Menu" => KeyCode::ext(0x5D, 0x5D),
        "Print" => KeyCode::ext(0x2C, 0x37),
        "Scroll_Lock" => KeyCode::new(0x91, 0x46),
        "Pause" => KeyCode::vk_only(0x13),
        "Num_Lock" => KeyCode::ext(0x90, 0x45),
        "minus" => KeyCode::new(0xBD, 0x0C),
        "equal" => KeyCode::new(0xBB, 0x0D),
        "bracketleft" => KeyCode::new(0xDB, 0x1A),
        "bracketright" => KeyCode::new(0xDD, 0x1B),
        "backslash" => KeyCode::new(0xDC, 0x2B),
        "semicolon" => KeyCode::new(0xBA, 0x27),
        "apostrophe" => KeyCode::new(0xDE, 0x28),
        "grave" => KeyCode::new(0xC0, 0x29),
        "comma" => KeyCode::new(0xBC, 0x33),
        "period" => KeyCode::new(0xBE, 0x34),
        "slash" => KeyCode::new(0xBF, 0x35),
        "KP_Enter" => KeyCode::ext(0x0D, 0x1C),
        "KP_Add" => KeyCode::new(0x6B, 0x4E),
        "KP_Subtract" => KeyCode::new(0x6D, 0x4A),
        "KP_Multiply" => KeyCode::new(0x6A, 0x37),
        "KP_Divide" => KeyCode::ext(0x6F, 0x35),
        "KP_Decimal" => KeyCode::new(0x6E, 0x53),
        "KP_0" => KeyCode::new(0x60, 0x52),
        "KP_1" => KeyCode::new(0x61, 0x4F),
        "KP_2" => KeyCode::new(0x62, 0x50),
        "KP_3" => KeyCode::new(0x63, 0x51),
        "KP_4" => KeyCode::new(0x64, 0x4B),
        "KP_5" => KeyCode::new(0x65, 0x4C),
        "KP_6" => KeyCode::new(0x66, 0x4D),
        "KP_7" => KeyCode::new(0x67, 0x47),
        "KP_8" => KeyCode::new(0x68, 0x48),
        "KP_9" => KeyCode::new(0x69, 0x49),
        "F1" => KeyCode::new(0x70, 0x3B),
        "F2" => KeyCode::new(0x71, 0x3C),
        "F3" => KeyCode::new(0x72, 0x3D),
        "F4" => KeyCode::new(0x73, 0x3E),
        "F5" => KeyCode::new(0x74, 0x3F),
        "F6" => KeyCode::new(0x75, 0x40),
        "F7" => KeyCode::new(0x76, 0x41),
        "F8" => KeyCode::new(0x77, 0x42),
        "F9" => KeyCode::new(0x78, 0x43),
        "F10" => KeyCode::new(0x79, 0x44),
        "F11" => KeyCode::new(0x7A, 0x57),
        "F12" => KeyCode::new(0x7B, 0x58),
        "Shift_L" => KeyCode::new(0x10, 0x2A),
        "Shift_R" => KeyCode::new(0xA1, 0x36),
        "Control_L" => KeyCode::new(0x11, 0x1D),
        "Control_R" => KeyCode::ext(0xA3, 0x1D),
        "Alt_L" => KeyCode::new(0x12, 0x38),
        "Alt_R" => KeyCode::ext(0xA4, 0x38),
        "Super_L" => KeyCode::ext(0x5B, 0x5B),
        "Super_R" => KeyCode::ext(0x5C, 0x5C),
        _ => letter_or_digit(name)?,
    };
    Some(code)
}

fn letter_or_digit(name: &str) -> Option<KeyCode> {
    let mut chars = name.chars();
    let letter = chars.next()?;
    if chars.next().is_some() {
        return None;
    }
    let code = match letter {
        'a' => KeyCode::new(0x41, 0x1E),
        'b' => KeyCode::new(0x42, 0x30),
        'c' => KeyCode::new(0x43, 0x2E),
        'd' => KeyCode::new(0x44, 0x20),
        'e' => KeyCode::new(0x45, 0x12),
        'f' => KeyCode::new(0x46, 0x21),
        'g' => KeyCode::new(0x47, 0x22),
        'h' => KeyCode::new(0x48, 0x23),
        'i' => KeyCode::new(0x49, 0x17),
        'j' => KeyCode::new(0x4A, 0x24),
        'k' => KeyCode::new(0x4B, 0x25),
        'l' => KeyCode::new(0x4C, 0x26),
        'm' => KeyCode::new(0x4D, 0x32),
        'n' => KeyCode::new(0x4E, 0x31),
        'o' => KeyCode::new(0x4F, 0x18),
        'p' => KeyCode::new(0x50, 0x19),
        'q' => KeyCode::new(0x51, 0x10),
        'r' => KeyCode::new(0x52, 0x13),
        's' => KeyCode::new(0x53, 0x1F),
        't' => KeyCode::new(0x54, 0x14),
        'u' => KeyCode::new(0x55, 0x16),
        'v' => KeyCode::new(0x56, 0x2F),
        'w' => KeyCode::new(0x57, 0x11),
        'x' => KeyCode::new(0x58, 0x2D),
        'y' => KeyCode::new(0x59, 0x15),
        'z' => KeyCode::new(0x5A, 0x2C),
        '0' => KeyCode::new(0x30, 0x0B),
        '1'..='9' => {
            let digit = letter.to_digit(10)? as u16;
            KeyCode::new(0x30 + digit, 0x01 + digit)
        }
        _ => return None,
    };
    Some(code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn letters_and_digits_use_the_physical_scancode() {
        assert_eq!(
            key_code("a"),
            Some(KeyCode {
                vk: 0x41,
                scan: 0x1E,
                extended: false,
                scancode: true
            })
        );
        assert_eq!(key_code("v").expect("v").scan, 0x2F);
        assert_eq!(key_code("1").expect("1").scan, 0x02);
        assert_eq!(key_code("0").expect("0").scan, 0x0B);
    }

    #[test]
    fn function_and_navigation_keys_are_mapped() {
        assert_eq!(key_code("F1").expect("F1").scan, 0x3B);
        assert_eq!(key_code("F12").expect("F12").scan, 0x58);
        let up = key_code("Up").expect("Up");
        assert_eq!((up.vk, up.scan, up.extended), (0x26, 0x48, true));
        let pause = key_code("Pause").expect("Pause");
        assert!(!pause.scancode, "Pause is injected by virtual key");
    }

    #[test]
    fn unknown_names_do_not_resolve() {
        assert!(key_code("hello").is_none());
        assert!(key_code("Enter").is_none());
        assert!(key_code("A").is_none());
        assert!(key_code("").is_none());
    }

    #[test]
    fn combinations_parse_modifiers_then_one_key() {
        let combo = parse_key_spec("ctrl+alt+t").expect("combo");
        assert_eq!(combo.modifiers, vec![Modifier::Ctrl, Modifier::Alt]);
        assert_eq!(combo.name, "t");
        assert_eq!(combo.key.scan, 0x14);

        let ctrl_v = parse_key_spec("ctrl+v").expect("ctrl+v");
        assert_eq!(ctrl_v.modifiers, vec![Modifier::Ctrl]);
        assert_eq!(ctrl_v.key.scan, 0x2F);

        let super_e = parse_key_spec("super+e").expect("super+e");
        assert_eq!(super_e.modifiers, vec![Modifier::Super]);
        assert_eq!(super_e.key.scan, 0x12);
    }

    #[test]
    fn a_modifier_key_travels_alone() {
        let shift = parse_key_spec("Shift_L").expect("Shift_L");
        assert!(shift.modifiers.is_empty());
        assert_eq!(shift.key.scan, 0x2A);
        assert!(parse_key_spec("ctrl+Shift_L").is_none());
    }

    #[test]
    fn malformed_combinations_are_ignored() {
        assert!(parse_key_spec("ctrl+").is_none());
        assert!(parse_key_spec("+v").is_none());
        assert!(parse_key_spec("ctrl+bogus").is_none());
        assert!(parse_key_spec("crtl+v").is_none());
        assert!(parse_key_spec("a+b").is_none());
        assert!(parse_key_spec("ctrl+v+alt").is_none());
        assert!(parse_key_spec("ctrl v").is_none());
    }

    #[test]
    fn the_spec_regex_is_the_one_in_the_contract() {
        assert!(valid_key_spec("ctrl+v"));
        assert!(valid_key_spec("KP_Enter"));
        assert!(valid_key_spec("F12"));
        assert!(valid_key_spec(&"a".repeat(40)));
        assert!(!valid_key_spec(&"a".repeat(41)));
        assert!(!valid_key_spec("ctrl v"));
        assert!(!valid_key_spec("ctrl-v"));
        assert!(!valid_key_spec("é"));
        assert!(!valid_key_spec(""));
    }

    #[test]
    fn modifiers_are_case_insensitive_but_names_are_not() {
        let combo = parse_key_spec("Ctrl+v").expect("Ctrl+v");
        assert_eq!(combo.modifiers, vec![Modifier::Ctrl]);
        assert!(parse_key_spec("ctrl+V").is_none());
    }
}
