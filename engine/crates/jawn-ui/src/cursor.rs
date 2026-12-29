//! CSS `cursor` keywords and the built-in cursor images the window backends show.
//!
//! `Cursor` is what the DOM's computed style carries for `cursor` (the last
//! keyword of a cursor list, so `cursor: var(--jawnos-cursor-pointer, pointer)`
//! resolves to `pointer`). The Wayland backend uploads `image()` as a `wl_shm`
//! cursor surface; X11 maps the shape onto an X cursor font glyph.
//!
//! The pictures are small drawn masks rather than the themed PNG files: the
//! engine has no filesystem/asset route for a CSS `url()` cursor yet, so the
//! keyword fallback is what paints. `url()` values are still parsed so the list
//! falls through to its keyword (or the inherited cursor when there is none).

/// One CSS `cursor` keyword.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Cursor {
    Auto,
    Default,
    Pointer,
    Text,
    Move,
    Grab,
    Grabbing,
    Wait,
    Progress,
    Help,
    Crosshair,
    NotAllowed,
    None,
    ContextMenu,
    Cell,
    VerticalText,
    Alias,
    Copy,
    AllScroll,
    ZoomIn,
    ZoomOut,
    ColResize,
    RowResize,
    NResize,
    EResize,
    SResize,
    WResize,
    NeResize,
    NwResize,
    SeResize,
    SwResize,
    EwResize,
    NsResize,
    NeswResize,
    NwseResize,
}

impl Default for Cursor {
    fn default() -> Self {
        Cursor::Auto
    }
}

impl Cursor {
    /// Parse one CSS cursor keyword (case-insensitive).
    pub fn from_keyword(word: &str) -> Option<Cursor> {
        Some(match word.trim().to_ascii_lowercase().as_str() {
            "auto" => Cursor::Auto,
            "default" => Cursor::Default,
            "pointer" => Cursor::Pointer,
            "text" => Cursor::Text,
            "move" => Cursor::Move,
            "grab" => Cursor::Grab,
            "grabbing" => Cursor::Grabbing,
            "wait" => Cursor::Wait,
            "progress" => Cursor::Progress,
            "help" => Cursor::Help,
            "crosshair" => Cursor::Crosshair,
            "not-allowed" | "no-drop" => Cursor::NotAllowed,
            "none" => Cursor::None,
            "context-menu" => Cursor::ContextMenu,
            "cell" => Cursor::Cell,
            "vertical-text" => Cursor::VerticalText,
            "alias" => Cursor::Alias,
            "copy" => Cursor::Copy,
            "all-scroll" => Cursor::AllScroll,
            "zoom-in" => Cursor::ZoomIn,
            "zoom-out" => Cursor::ZoomOut,
            "col-resize" => Cursor::ColResize,
            "row-resize" => Cursor::RowResize,
            "n-resize" => Cursor::NResize,
            "e-resize" => Cursor::EResize,
            "s-resize" => Cursor::SResize,
            "w-resize" => Cursor::WResize,
            "ne-resize" => Cursor::NeResize,
            "nw-resize" => Cursor::NwResize,
            "se-resize" => Cursor::SeResize,
            "sw-resize" => Cursor::SwResize,
            "ew-resize" => Cursor::EwResize,
            "ns-resize" => Cursor::NsResize,
            "nesw-resize" => Cursor::NeswResize,
            "nwse-resize" => Cursor::NwseResize,
            _ => return None,
        })
    }

    /// The keyword `getComputedStyle(element).cursor` reports.
    pub fn css_name(self) -> &'static str {
        match self {
            Cursor::Auto => "auto",
            Cursor::Default => "default",
            Cursor::Pointer => "pointer",
            Cursor::Text => "text",
            Cursor::Move => "move",
            Cursor::Grab => "grab",
            Cursor::Grabbing => "grabbing",
            Cursor::Wait => "wait",
            Cursor::Progress => "progress",
            Cursor::Help => "help",
            Cursor::Crosshair => "crosshair",
            Cursor::NotAllowed => "not-allowed",
            Cursor::None => "none",
            Cursor::ContextMenu => "context-menu",
            Cursor::Cell => "cell",
            Cursor::VerticalText => "vertical-text",
            Cursor::Alias => "alias",
            Cursor::Copy => "copy",
            Cursor::AllScroll => "all-scroll",
            Cursor::ZoomIn => "zoom-in",
            Cursor::ZoomOut => "zoom-out",
            Cursor::ColResize => "col-resize",
            Cursor::RowResize => "row-resize",
            Cursor::NResize => "n-resize",
            Cursor::EResize => "e-resize",
            Cursor::SResize => "s-resize",
            Cursor::WResize => "w-resize",
            Cursor::NeResize => "ne-resize",
            Cursor::NwResize => "nw-resize",
            Cursor::SeResize => "se-resize",
            Cursor::SwResize => "sw-resize",
            Cursor::EwResize => "ew-resize",
            Cursor::NsResize => "ns-resize",
            Cursor::NeswResize => "nesw-resize",
            Cursor::NwseResize => "nwse-resize",
        }
    }

    /// The hand-drawn picture for this cursor. `Cursor::None` is a one-pixel
    /// transparent image so the pointer disappears.
    pub fn image(self) -> CursorImage {
        match self {
            Cursor::None => CursorImage {
                width: 1,
                height: 1,
                hot_x: 0,
                hot_y: 0,
                pixels: vec![0],
            },
            Cursor::Pointer | Cursor::Grab | Cursor::Grabbing => {
                CursorImage::from_mask(HAND, 4, 0)
            }
            Cursor::Text | Cursor::VerticalText => CursorImage::from_mask(IBEAM, 3, 8),
            Cursor::Crosshair | Cursor::Cell => CursorImage::from_mask(CROSSHAIR, 7, 7),
            Cursor::Move
            | Cursor::AllScroll
            | Cursor::ColResize
            | Cursor::RowResize
            | Cursor::NResize
            | Cursor::EResize
            | Cursor::SResize
            | Cursor::WResize
            | Cursor::NeResize
            | Cursor::NwResize
            | Cursor::SeResize
            | Cursor::SwResize
            | Cursor::EwResize
            | Cursor::NsResize
            | Cursor::NeswResize
            | Cursor::NwseResize => CursorImage::from_mask(MOVE, 7, 7),
            Cursor::NotAllowed => not_allowed_image(),
            _ => CursorImage::from_mask(ARROW, 0, 0),
        }
    }
}

/// One ARGB8888 (premultiplied) cursor picture and its hotspot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CursorImage {
    pub width: u32,
    pub height: u32,
    pub hot_x: i32,
    pub hot_y: i32,
    /// Row-major premultiplied ARGB words.
    pub pixels: Vec<u32>,
}

const WHITE: u32 = 0xFFFF_FFFF;
const BLACK: u32 = 0xFF00_0000;

impl CursorImage {
    fn from_mask(rows: &[&str], hot_x: i32, hot_y: i32) -> CursorImage {
        let height = rows.len() as u32;
        let width = rows
            .iter()
            .map(|row| row.chars().count())
            .max()
            .unwrap_or(0) as u32;
        let mut pixels = vec![0u32; (width * height) as usize];
        for (y, row) in rows.iter().enumerate() {
            for (x, ch) in row.chars().enumerate() {
                match ch {
                    'o' => pixels[y * width as usize + x] = WHITE,
                    '#' => pixels[y * width as usize + x] = BLACK,
                    _ => {}
                }
            }
        }
        outline(&mut pixels, width, height);
        CursorImage {
            width,
            height,
            hot_x,
            hot_y,
            pixels,
        }
    }

    /// The image as native-endian ARGB bytes for a `wl_shm` buffer.
    pub fn argb_bytes(&self) -> Vec<u8> {
        let mut bytes = Vec::with_capacity(self.pixels.len() * 4);
        for word in &self.pixels {
            bytes.extend_from_slice(&word.to_ne_bytes());
        }
        bytes
    }
}

/// Add a one-pixel black edge around the drawn shape so a white pointer reads
/// on a light desktop too.
fn outline(pixels: &mut [u32], width: u32, height: u32) {
    let original = pixels.to_vec();
    let at = |x: i32, y: i32| -> bool {
        if x < 0 || y < 0 || x >= width as i32 || y >= height as i32 {
            return false;
        }
        original[(y as usize) * (width as usize) + x as usize] != 0
    };
    for y in 0..height as i32 {
        for x in 0..width as i32 {
            if at(x, y) {
                continue;
            }
            if at(x - 1, y) || at(x + 1, y) || at(x, y - 1) || at(x, y + 1) {
                pixels[(y as usize) * (width as usize) + x as usize] = BLACK;
            }
        }
    }
}

/// A white arrow with a black edge, hotspot at the tip.
const ARROW: &[&str] = &[
    "o...........",
    "oo..........",
    "ooo.........",
    "oooo........",
    "ooooo.......",
    "oooooo......",
    "ooooooo.....",
    "oooooooo....",
    "ooooooooo...",
    "oooooooooo..",
    "ooooo####...",
    "ooo.oooo....",
    "oo..oooo....",
    "o....oooo...",
    "......ooo...",
];

/// A white pointing hand, hotspot at the fingertip.
const HAND: &[&str] = &[
    "....oo.......",
    "...oooo......",
    "...oooo......",
    "...oooo......",
    "...oooooo....",
    "...ooooooooo.",
    "...oooooooooo",
    "o..oooooooooo",
    "oo.oooooooooo",
    "ooo.ooooooooo",
    "ooooooooooooo",
    ".ooooooooooo.",
    "..ooooooooo..",
    "...ooooooo...",
    "....oooooo...",
    ".....oooo....",
];

/// An I-beam text caret, hotspot in the middle.
const IBEAM: &[&str] = &[
    "..###..",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "...o...",
    "..###..",
];

/// A crosshair, hotspot at the crossing.
const CROSSHAIR: &[&str] = &[
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    "oooooooooooooooo",
    "oooooooooooooooo",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
];

/// A four-way move fleur, hotspot at the centre.
const MOVE: &[&str] = &[
    ".......oo.......",
    "......oooo......",
    ".....oooooo.....",
    ".......oo.......",
    ".......oo.......",
    ".......oo.......",
    "..oo...oo...oo..",
    ".oooo..oo..oooo.",
    "oooooooooooooooo",
    "oooooooooooooooo",
    ".oooo..oo..oooo.",
    "..oo...oo...oo..",
    ".......oo.......",
    ".......oo.......",
    ".....oooooo.....",
    "......oooo......",
];

/// A blocked circle with a slash, drawn by distance so it stays round.
fn not_allowed_image() -> CursorImage {
    const SIZE: i32 = 16;
    let mut pixels = vec![0u32; (SIZE * SIZE) as usize];
    let centre = (SIZE as f32 - 1.0) / 2.0;
    for y in 0..SIZE {
        for x in 0..SIZE {
            let dx = x as f32 - centre;
            let dy = y as f32 - centre;
            let r = (dx * dx + dy * dy).sqrt();
            let ring = (r - 6.0).abs() <= 1.1;
            let slash = (dx - dy).abs() <= 0.9 && r <= 6.2;
            if ring || slash {
                pixels[(y * SIZE + x) as usize] = WHITE;
            }
        }
    }
    outline(&mut pixels, SIZE as u32, SIZE as u32);
    CursorImage {
        width: SIZE as u32,
        height: SIZE as u32,
        hot_x: centre as i32,
        hot_y: centre as i32,
        pixels,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keywords_round_trip() {
        for name in [
            "auto",
            "default",
            "pointer",
            "text",
            "move",
            "grab",
            "grabbing",
            "wait",
            "progress",
            "help",
            "crosshair",
            "not-allowed",
            "none",
            "context-menu",
            "cell",
            "vertical-text",
            "alias",
            "copy",
            "all-scroll",
            "zoom-in",
            "zoom-out",
            "col-resize",
            "row-resize",
            "n-resize",
            "e-resize",
            "s-resize",
            "w-resize",
            "ne-resize",
            "nw-resize",
            "se-resize",
            "sw-resize",
            "ew-resize",
            "ns-resize",
            "nesw-resize",
            "nwse-resize",
        ] {
            let cursor = Cursor::from_keyword(name).expect(name);
            assert_eq!(cursor.css_name(), name);
        }
        assert_eq!(Cursor::from_keyword("POINTER"), Some(Cursor::Pointer));
        assert_eq!(Cursor::from_keyword("no-drop"), Some(Cursor::NotAllowed));
        assert_eq!(Cursor::from_keyword("url(x.png)"), None);
        assert_eq!(Cursor::from_keyword(""), None);
    }

    #[test]
    fn shapes_have_pixels_and_valid_hotspots() {
        for cursor in [
            Cursor::Auto,
            Cursor::Pointer,
            Cursor::Text,
            Cursor::Crosshair,
            Cursor::Move,
            Cursor::NotAllowed,
            Cursor::None,
        ] {
            let image = cursor.image();
            assert_eq!(image.pixels.len(), (image.width * image.height) as usize);
            assert!(
                image.hot_x >= 0 && image.hot_x < image.width as i32,
                "{cursor:?} hotspot x"
            );
            assert!(
                image.hot_y >= 0 && image.hot_y < image.height as i32,
                "{cursor:?} hotspot y"
            );
        }
        assert_ne!(Cursor::Pointer.image(), Cursor::Default.image());
        assert_ne!(Cursor::Text.image(), Cursor::Default.image());
        assert_eq!(Cursor::Default.image(), Cursor::Auto.image());
    }

    #[test]
    fn pointer_image_offers_white_ink_with_a_dark_edge() {
        let image = Cursor::Pointer.image();
        assert!(image.pixels.iter().any(|&p| p == WHITE));
        assert!(image.pixels.iter().any(|&p| p == BLACK));
        assert!(image.pixels.iter().any(|&p| p == 0));
        assert_eq!(Cursor::None.image().pixels, vec![0]);
        assert_eq!(image.argb_bytes().len(), image.pixels.len() * 4);
    }
}
