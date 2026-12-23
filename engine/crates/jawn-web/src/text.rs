//! The web engine's text seam: measurement, whitespace collapsing and
//! line-break decisions.
//!
//! `layout.rs` asks a [`TextEngine`] for every text width and for every word /
//! break decision, so this module is the future home of the Rust text stack:
//! font loading and fallback, shaping and glyph rasterization, Unicode
//! line-breaking (UAX #14) and bidi. Today only `jawn-ui`'s bitmap metrics
//! back it — [`UiTextEngine`] keeps the behaviour of the first inline-layout
//! slice (measure with `jawn_ui::text_size`, collapse runs of whitespace to a
//! single space, wrap on whitespace) and defines the break opportunities the
//! stack widens: after whitespace, after a hyphen, and between CJK ideographs.
//! A real engine plugs in as another [`TextEngine`] impl and no layout code
//! changes; the crate still depends only on `jawn-ui`.

/// One item the seam splits a text node into: an unbreakable run, or a
/// collapsed space (a whitespace run yields one `Space`, never two).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TextPiece {
    /// A run of characters with no break opportunity inside it.
    Word(String),
    /// A collapsed space; a break opportunity between the runs around it.
    Space,
}

/// The default text engine: `jawn-ui` metrics, whitespace collapsing and the
/// break rules below. Stateless and cheap to clone.
#[derive(Debug, Clone, Copy, Default)]
pub struct UiTextEngine;

/// Everything layout needs from a text backend.
///
/// Implementations own metrics and break rules; layout never measures a string
/// or splits one character by character itself.
pub trait TextEngine {
    /// The advance width of already-collapsed `text` at `scale`.
    fn width(&self, text: &str, scale: i32) -> i32;

    /// The advance width of one collapsed space at `scale` — the separator
    /// layout inserts between runs.
    fn space_width(&self, scale: i32) -> i32;

    /// `text` with every whitespace run collapsed to a single space and the
    /// outer whitespace trimmed away.
    fn collapse(&self, text: &str) -> String;

    /// Split `text` into unbreakable runs and collapsed spaces, in order.
    fn pieces(&self, text: &str) -> Vec<TextPiece>;

    /// Whether a line may break between `previous` and `next`: after
    /// whitespace, after a hyphen, and between CJK ideographs (and the
    /// similar syllabics, kana and halfwidth blocks).
    fn break_before(&self, previous: char, next: char) -> bool;

    /// Break a `run` that is wider than `width` on its own at the last
    /// opportunity that still fits, returning the head and the tail to carry
    /// to the next line. `None` leaves the run whole (overflowing), which is
    /// what a run with no break opportunity inside it does today.
    fn split_to_fit(&self, run: &str, scale: i32, width: i32) -> Option<(String, String)> {
        if width <= 0 {
            return None;
        }
        let chars: Vec<char> = run.chars().collect();
        if chars.len() < 2 || self.width(run, scale) <= width {
            return None;
        }
        let mut best = 0usize;
        for index in 1..chars.len() {
            if !self.break_before(chars[index - 1], chars[index]) {
                continue;
            }
            let head: String = chars[..index].iter().collect();
            if self.width(&head, scale) > width {
                break;
            }
            best = index;
        }
        if best == 0 {
            return None;
        }
        Some((
            chars[..best].iter().collect(),
            chars[best..].iter().collect(),
        ))
    }
}

impl UiTextEngine {
    /// A CJK-ish character: ideographs (U+4E00..=U+9FFF and the extension
    /// planes), CJK radicals and symbols, Hiragana, Katakana, Bopomofo and the
    /// Halfwidth/Fullwidth Forms blocks.
    fn is_cjk(ch: char) -> bool {
        matches!(
            ch as u32,
            0x2E80..=0x2FFF
                | 0x3000..=0x303F
                | 0x3040..=0x30FF
                | 0x31C0..=0x31FF
                | 0x3400..=0x4DBF
                | 0x4E00..=0x9FFF
                | 0xF900..=0xFAFF
                | 0xFF00..=0xFFEF
                | 0x20000..=0x2FA1F
        )
    }
}

impl TextEngine for UiTextEngine {
    fn width(&self, text: &str, scale: i32) -> i32 {
        jawn_ui::text_size(text, scale).0
    }

    fn space_width(&self, scale: i32) -> i32 {
        jawn_ui::text_size(" ", scale).0
    }

    fn collapse(&self, text: &str) -> String {
        text.split_whitespace().collect::<Vec<_>>().join(" ")
    }

    fn pieces(&self, text: &str) -> Vec<TextPiece> {
        let mut pieces: Vec<TextPiece> = Vec::new();
        let mut word = String::new();
        for ch in text.chars() {
            if ch.is_whitespace() {
                if !word.is_empty() {
                    pieces.push(TextPiece::Word(std::mem::take(&mut word)));
                }
                if pieces.last() != Some(&TextPiece::Space) {
                    pieces.push(TextPiece::Space);
                }
            } else {
                word.push(ch);
            }
        }
        if !word.is_empty() {
            pieces.push(TextPiece::Word(word));
        }
        pieces
    }

    fn break_before(&self, previous: char, next: char) -> bool {
        previous.is_whitespace()
            || previous == '-'
            || (Self::is_cjk(previous) && Self::is_cjk(next))
    }
}

/// The engine layout uses for measurement and break decisions.
pub fn engine() -> UiTextEngine {
    UiTextEngine
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ui_engine_collapses_runs_of_whitespace() {
        let engine = engine();
        assert_eq!(engine.collapse("  a \t\n b  "), "a b");
        assert_eq!(engine.collapse("   "), "");
    }

    #[test]
    fn ui_engine_measures_through_the_ui_metrics() {
        let engine = engine();
        assert_eq!(engine.width("ab", 1), jawn_ui::text_size("ab", 1).0);
        assert_eq!(engine.space_width(1), jawn_ui::text_size(" ", 1).0);
    }

    #[test]
    fn ui_engine_offers_space_hyphen_and_cjk_break_opportunities() {
        let engine = engine();
        assert!(engine.break_before(' ', 'a'), "after whitespace");
        assert!(engine.break_before('-', 'a'), "after a hyphen");
        assert!(engine.break_before('中', '文'), "between ideographs");
        assert!(!engine.break_before('a', 'b'), "inside a word");
    }

    #[test]
    fn ui_engine_splits_text_into_words_and_collapsed_spaces() {
        let engine = engine();
        assert_eq!(
            engine.pieces(" one  two\tthree "),
            vec![
                TextPiece::Space,
                TextPiece::Word("one".into()),
                TextPiece::Space,
                TextPiece::Word("two".into()),
                TextPiece::Space,
                TextPiece::Word("three".into()),
                TextPiece::Space,
            ]
        );
    }
}
