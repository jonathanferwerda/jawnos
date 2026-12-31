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

use std::collections::HashMap;
use std::sync::{Arc, OnceLock, RwLock};

use jawn_ui::{Color, ImageData, Node, Rect};

use crate::font::FontStack;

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

/// One shaped glyph from a text backend: its advance width and whether the
/// backend had to fall back to a replacement glyph.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ShapedGlyph {
    pub ch: char,
    pub advance: i32,
    pub fallback: bool,
}

/// Everything layout needs from a text backend.
///
/// Implementations own metrics and break rules; layout never measures a string
/// or splits one character by character itself.
pub trait TextEngine {
    /// The advance width of already-collapsed `text` at `scale`.
    fn width(&self, text: &str, scale: i32) -> i32;

    /// Shape `text` into per-glyph advances and fallback flags.
    fn shape(&self, text: &str, scale: i32) -> Vec<ShapedGlyph> {
        text.chars()
            .map(|ch| ShapedGlyph {
                ch,
                advance: jawn_ui::text_size(&ch.to_string(), scale).0,
                fallback: false,
            })
            .collect()
    }

    /// Whether the backend has a dedicated glyph for `ch`.
    fn has_glyph(&self, _ch: char) -> bool {
        true
    }

    /// Advance width of one glyph at `scale`.
    fn glyph_advance(&self, ch: char, scale: i32) -> i32 {
        jawn_ui::text_size(&ch.to_string(), scale).0
    }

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
            let mut end = index;
            let mut hyphen = false;
            if chars[index - 1] == '\u{00ad}' {
                end = index - 1;
                hyphen = true;
            }
            let mut head: String = chars[..end].iter().collect();
            if hyphen {
                head.push('-');
            }
            if self.width(&head, scale) > width {
                break;
            }
            best = index;
        }
        if best == 0 {
            return None;
        }
        let mut head: String = chars[..best].iter().collect();
        if head.ends_with('\u{00ad}') {
            head.pop();
            head.push('-');
        }
        Some((head, chars[best..].iter().collect()))
    }
}

impl UiTextEngine {
    /// CSS-collapsible whitespace: space, tab, line feed, carriage return and
    /// form feed. Other Unicode spaces (NBSP, ideographic space) stay text.
    fn is_collapsible_space(ch: char) -> bool {
        matches!(ch, ' ' | '\t' | '\n' | '\r' | '\u{000c}')
    }

    /// Visible text for measurement: zero-width controls drop out and a
    /// no-break space measures as a space glyph.
    fn measure_text(text: &str) -> String {
        if !text
            .chars()
            .any(|ch| matches!(ch, '\u{200b}' | '\u{00ad}' | '\u{feff}' | '\u{00a0}'))
        {
            return text.to_string();
        }
        text.chars()
            .filter(|ch| !matches!(ch, '\u{200b}' | '\u{00ad}' | '\u{feff}'))
            .map(|ch| if ch == '\u{00a0}' { ' ' } else { ch })
            .collect()
    }

    /// Punctuation that must stay with the run before it (closing brackets,
    /// sentence punctuation and the CJK closing marks).
    fn is_closing_punctuation(ch: char) -> bool {
        matches!(
            ch,
            ')' | ']' | '}' | '.' | ',' | ';' | ':' | '!' | '?' | '%' | '\u{3001}' | '\u{3002}'
                | '\u{300d}' | '\u{300f}' | '\u{3011}' | '\u{3015}' | '\u{ff09}' | '\u{ff3d}'
                | '\u{ff5d}'
        )
    }

    /// Punctuation that sticks to the run after it (opening brackets and the
    /// CJK opening marks).
    fn is_opening_punctuation(ch: char) -> bool {
        matches!(
            ch,
            '(' | '[' | '{' | '\u{300c}' | '\u{300e}' | '\u{3010}' | '\u{3014}' | '\u{ff08}'
                | '\u{ff3b}' | '\u{ff5b}'
        )
    }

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
    fn shape(&self, text: &str, scale: i32) -> Vec<ShapedGlyph> {
        let cleaned = Self::measure_text(text);
        cleaned
            .chars()
            .map(|ch| ShapedGlyph {
                ch,
                advance: self.glyph_advance(ch, scale),
                fallback: !self.has_glyph(ch) && !ch.is_whitespace(),
            })
            .collect()
    }

    fn has_glyph(&self, ch: char) -> bool {
        jawn_ui::has_glyph(ch)
    }

    fn glyph_advance(&self, ch: char, scale: i32) -> i32 {
        let mut buffer = [0u8; 4];
        let encoded = ch.encode_utf8(&mut buffer);
        (jawn_ui::text_size(encoded, 1).0 + 1) * scale.max(1)
    }

    fn space_width(&self, scale: i32) -> i32 {
        jawn_ui::text_size(" ", scale).0
    }

    fn width(&self, text: &str, scale: i32) -> i32 {
        // The bitmap mono metrics are linear in scale, so one
        // `jawn_ui::text_size` call measures a whole line: the same sum as
        // shaping each glyph and adding its advance, without a per-character
        // `text_size` call and `String` allocation (job 00000981: text
        // measurement was most of a DOM-change scene rebuild).
        let scale = scale.max(1);
        if !text
            .chars()
            .any(|ch| matches!(ch, '\u{200b}' | '\u{00ad}' | '\u{feff}' | '\u{00a0}'))
        {
            return jawn_ui::text_size(text, scale).0;
        }
        let cleaned = Self::measure_text(text);
        cleaned
            .split('\n')
            .map(|line| {
                if line.is_empty() {
                    0
                } else {
                    jawn_ui::text_size(line, scale).0
                }
            })
            .max()
            .unwrap_or(0)
    }

    fn collapse(&self, text: &str) -> String {
        // CSS collapses spaces, tabs, newlines and form feeds; a no-break
        // space is ordinary text and survives the collapse.
        let mut out = String::new();
        let mut pending_space = false;
        for ch in text.chars() {
            if Self::is_collapsible_space(ch) {
                pending_space = !out.is_empty();
            } else {
                if pending_space {
                    out.push(' ');
                    pending_space = false;
                }
                out.push(ch);
            }
        }
        out
    }

    fn pieces(&self, text: &str) -> Vec<TextPiece> {
        let mut pieces: Vec<TextPiece> = Vec::new();
        let mut word = String::new();
        for ch in text.chars() {
            if Self::is_collapsible_space(ch) {
                if !word.is_empty() {
                    pieces.push(TextPiece::Word(std::mem::take(&mut word)));
                }
                if pieces.last() != Some(&TextPiece::Space) {
                    pieces.push(TextPiece::Space);
                }
            } else if ch == '\u{200b}' || ch == '\u{00ad}' || ch == '\u{feff}' {
                // Zero-width break opportunities split the run without
                // adding a space; the control itself is never painted.
                if !word.is_empty() {
                    pieces.push(TextPiece::Word(std::mem::take(&mut word)));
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
        if matches!(previous, '\u{200b}' | '\u{00ad}') || matches!(next, '\u{200b}' | '\u{00ad}') {
            return true;
        }
        if previous == '\u{00a0}' || next == '\u{00a0}' || previous == '\u{feff}' || next == '\u{feff}' {
            return false;
        }
        if Self::is_collapsible_space(previous) {
            return true;
        }
        if Self::is_closing_punctuation(next) || Self::is_opening_punctuation(previous) {
            return false;
        }
        previous == '-' || previous == '/' || (Self::is_cjk(previous) && Self::is_cjk(next))
    }
}

/// A real-font text engine: hmtx advances from an installed [`FontStack`]
/// (with the fallback chain for missing glyphs), while whitespace collapsing
/// and break decisions stay the shared rules below.
#[derive(Debug, Clone)]
pub struct FontTextEngine {
    stack: Arc<FontStack>,
}

impl FontTextEngine {
    pub fn new(stack: Arc<FontStack>) -> FontTextEngine {
        FontTextEngine { stack }
    }

    fn pixel_size(scale: i32) -> i32 {
        scale.max(1) * jawn_ui::GLYPH_HEIGHT
    }
}

impl TextEngine for FontTextEngine {
    fn shape(&self, text: &str, scale: i32) -> Vec<ShapedGlyph> {
        let cleaned = UiTextEngine::measure_text(text);
        let px = Self::pixel_size(scale);
        let mut previous: Option<char> = None;
        cleaned
            .chars()
            .map(|ch| {
                let kern = previous
                    .map(|prev| self.stack.kerning_px(prev, ch, px).round() as i32)
                    .unwrap_or(0);
                let glyph = ShapedGlyph {
                    ch,
                    advance: self.stack.advance_px(ch, px).0 + kern,
                    fallback: !self.stack.has_glyph(ch) && !ch.is_whitespace(),
                };
                previous = Some(ch);
                glyph
            })
            .collect()
    }

    fn has_glyph(&self, ch: char) -> bool {
        self.stack.has_glyph(ch)
    }

    fn glyph_advance(&self, ch: char, scale: i32) -> i32 {
        self.stack.advance_px(ch, Self::pixel_size(scale)).0.max(0)
    }

    fn space_width(&self, scale: i32) -> i32 {
        self.stack.advance_px(' ', Self::pixel_size(scale)).0.max(1)
    }

    fn width(&self, text: &str, scale: i32) -> i32 {
        let cleaned = UiTextEngine::measure_text(text);
        let px_size = Self::pixel_size(scale);
        let px = px_size as f32;
        cleaned
            .split('\n')
            .map(|line| {
                if line.is_empty() {
                    return 0;
                }
                let mut total = 0.0f32;
                let mut previous: Option<char> = None;
                for ch in line.chars() {
                    if let Some((index, gid)) = self.stack.font_for(ch) {
                        if let Some(font) = self.stack.font(index) {
                            total += font.advance_units(gid) as f32 * px
                                / font.units_per_em().max(1) as f32;
                        }
                    } else if let Some(font) = self.stack.primary() {
                        total += font.advance_units(0) as f32 * px
                            / font.units_per_em().max(1) as f32;
                    }
                    if let Some(prev) = previous {
                        total += self.stack.kerning_px(prev, ch, px_size);
                    }
                    previous = Some(ch);
                }
                (total + 0.5).floor() as i32
            })
            .max()
            .unwrap_or(0)
    }

    fn collapse(&self, text: &str) -> String {
        UiTextEngine.collapse(text)
    }

    fn pieces(&self, text: &str) -> Vec<TextPiece> {
        UiTextEngine.pieces(text)
    }

    fn break_before(&self, previous: char, next: char) -> bool {
        UiTextEngine.break_before(previous, next)
    }
}

static FONT_STACK: OnceLock<RwLock<Option<Arc<FontStack>>>> = OnceLock::new();

fn font_stack_cell() -> &'static RwLock<Option<Arc<FontStack>>> {
    FONT_STACK.get_or_init(|| RwLock::new(None))
}

/// Install or clear the process-wide real font fallback chain. With a stack
/// installed [`engine`] measures with real hmtx advances and layout paints
/// glyphs rasterized from the font files; with none it keeps the bitmap
/// metrics.
pub fn set_font_stack(stack: Option<Arc<FontStack>>) {
    if let Ok(mut guard) = font_stack_cell().write() {
        *guard = stack;
    }
}

/// The active real font fallback chain, if one is installed.
pub fn font_stack() -> Option<Arc<FontStack>> {
    font_stack_cell().read().ok().and_then(|guard| guard.clone())
}

static FAMILY_STACKS: OnceLock<RwLock<HashMap<String, Option<Arc<FontStack>>>>> = OnceLock::new();

fn family_stack_cell() -> &'static RwLock<HashMap<String, Option<Arc<FontStack>>>> {
    FAMILY_STACKS.get_or_init(|| RwLock::new(HashMap::new()))
}

/// The real font stack for one CSS `font-family` list, loaded from the
/// installed font catalog and cached by normalized list. `None` when no face
/// in the list could be loaded, leaving the caller on the default stack.
pub fn stack_for_family(css: &str) -> Option<Arc<FontStack>> {
    let key = css.trim().to_ascii_lowercase();
    if key.is_empty() {
        return None;
    }
    if let Ok(guard) = family_stack_cell().read() {
        if let Some(found) = guard.get(&key) {
            return found.clone();
        }
    }
    let loaded = FontStack::for_family_list(css).map(Arc::new);
    if let Ok(mut guard) = family_stack_cell().write() {
        // The key is page-controlled CSS: bound the cache so a page
        // minting distinct font-family strings cannot grow it without
        // limit (each miss also loads/parses font files).
        if guard.len() >= 32 && !guard.contains_key(&key) {
            guard.clear();
        }
        guard.insert(key, loaded.clone());
    }
    loaded
}

pub fn raster_text_image(
    stack: &FontStack,
    width: i32,
    height: i32,
    text: &str,
    scale: i32,
    color: Color,
) -> Option<ImageData> {
    let width = width.max(1) as u32;
    let height = height.max(1) as u32;
    let px = scale.max(1) * jawn_ui::GLYPH_HEIGHT;
    let cleaned = UiTextEngine::measure_text(text);
    let glyphs: Vec<char> = cleaned.chars().filter(|ch| *ch != '\n').collect();
    if glyphs.iter().all(|ch| ch.is_whitespace()) {
        return None;
    }
    let ascent = stack.ascent_px(px).max(1);
    let descent = stack.descent_px(px).max(0);
    let line = (ascent + descent).max(1);
    let baseline = ((height as i32 * ascent) / line).clamp(0, height as i32);
    let mut pixels = vec![Color::TRANSPARENT; (width as usize) * (height as usize)];
    let mut pen_x = 0i32;
    for ch in glyphs {
        let (advance, _) = stack.advance_px(ch, px);
        if let Some((_, glyph)) = stack.rasterize_char(ch, px) {
            let x0 = pen_x + glyph.left;
            let y0 = baseline + glyph.top;
            for gy in 0..glyph.height as i32 {
                let dy = y0 + gy;
                if dy < 0 || dy >= height as i32 {
                    continue;
                }
                for gx in 0..glyph.width as i32 {
                    let dx = x0 + gx;
                    if dx < 0 || dx >= width as i32 {
                        continue;
                    }
                    let coverage = glyph.alpha_at(gx as u32, gy as u32);
                    if coverage == 0 {
                        continue;
                    }
                    let alpha = ((coverage as u32 * color.a as u32 + 127) / 255) as u8;
                    let source = Color::rgba(color.r, color.g, color.b, alpha);
                    let index = (dy as usize) * (width as usize) + dx as usize;
                    pixels[index] = source.blend_over(pixels[index]);
                }
            }
        }
        pen_x += advance.max(0);
    }
    Some(ImageData {
        width,
        height,
        pixels,
    })
}

/// Advance width of `text` at bitmap `scale` under `stack`: the pen total
/// [`raster_text_image`] paints with (hmtx advances, no kerning, newlines
/// dropped), so a caller measuring with this width paints exactly that wide.
pub fn stack_text_width(stack: &FontStack, text: &str, scale: i32) -> i32 {
    let px = scale.max(1) * jawn_ui::GLYPH_HEIGHT;
    UiTextEngine::measure_text(text)
        .chars()
        .filter(|ch| *ch != '\n')
        .map(|ch| stack.advance_px(ch, px).0.max(0))
        .sum()
}

/// A scene node for one painted text run: an image rasterized from the active
/// real font stack when one is installed, else the bitmap text node.
pub fn text_node(bounds: Rect, text: &str, color: Color, scale: i32) -> Node {
    if let Some(stack) = font_stack() {
        if let Some(image) =
            raster_text_image(&stack, bounds.width, bounds.height, text, scale, color)
        {
            return Node::image(bounds, image);
        }
    }
    Node::text(bounds, text, color, scale)
}

/// A text run painted with the stack resolved from `family` (a CSS
/// `font-family` list), falling back to [`text_node`] when the list cannot be
/// loaded or is empty.
pub fn text_node_for_family(
    bounds: Rect,
    text: &str,
    color: Color,
    scale: i32,
    family: &str,
) -> Node {
    if !family.trim().is_empty() {
        if let Some(stack) = stack_for_family(family) {
            if let Some(image) =
                raster_text_image(&stack, bounds.width, bounds.height, text, scale, color)
            {
                return Node::image(bounds, image);
            }
        }
    }
    text_node(bounds, text, color, scale)
}

/// The engine layout uses for measurement and break decisions.
pub fn engine() -> Box<dyn TextEngine> {
    if let Some(stack) = font_stack() {
        Box::new(FontTextEngine::new(stack))
    } else {
        Box::new(UiTextEngine)
    }
}

/// The measurement engine for a CSS `font-family` list, falling back to
/// [`engine`] when the list is empty or no face resolves.
pub fn engine_for(family: &str) -> Box<dyn TextEngine> {
    if !family.trim().is_empty() {
        if let Some(stack) = stack_for_family(family) {
            return Box::new(FontTextEngine::new(stack));
        }
    }
    engine()
}

/// Expand `\t` to the next tab stop `tab_px` pixels wide, measuring each
/// character with the bitmap metrics for `scale` (for layout measurement and
/// painting). A leading or empty line tab fills a full tab stop.
pub fn expand_tabs(text: &str, scale: i32, tab_px: i32) -> String {
    let engine = engine();
    let tab_px = tab_px.max(1);
    let space = engine.space_width(scale).max(1);
    let mut out = String::with_capacity(text.len());
    let mut column = 0i32;
    for ch in text.chars() {
        if ch == '\t' {
            let target = ((column / tab_px) + 1) * tab_px;
            while column < target {
                out.push(' ');
                column += space;
            }
        } else {
            out.push(ch);
            column += engine.glyph_advance(ch, scale);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ui_engine_collapses_runs_of_whitespace() {
        let engine = engine();
        assert_eq!(engine.collapse("  a \t\n b  "), "a b");
        assert_eq!(engine.collapse("   "), "");
        assert_eq!(engine.collapse(" a\u{00a0}b "), "a\u{00a0}b");
        assert_eq!(
            engine.pieces("a\u{00a0}b"),
            vec![TextPiece::Word("a\u{00a0}b".into())]
        );
    }

    #[test]
    fn line_break_respects_punctuation_nbsp_and_zero_width_controls() {
        let engine = engine();
        assert!(!engine.break_before('a', ','), "no break before a comma");
        assert!(!engine.break_before('(', 'a'), "no break after an open paren");
        assert!(engine.break_before('-', 'a'), "break after a hyphen");
        assert!(engine.break_before('/', 'a'), "break after a slash");
        assert!(!engine.break_before('a', '\u{00a0}'), "no break before NBSP");
        assert!(!engine.break_before('\u{00a0}', 'b'), "no break after NBSP");
        assert!(engine.break_before('\u{200b}', 'a'), "ZWSP is a break");
        assert!(engine.break_before('a', '\u{200b}'), "ZWSP is a break");
        assert_eq!(engine.width("a\u{200b}b", 1), engine.width("ab", 1));
        assert_eq!(engine.width("a\u{00a0}b", 1), engine.width("a b", 1));
        assert_eq!(
            engine.pieces("foo\u{200b}bar\u{00ad}baz"),
            vec![
                TextPiece::Word("foo".into()),
                TextPiece::Word("bar".into()),
                TextPiece::Word("baz".into()),
            ]
        );
    }

    #[test]
    fn soft_hyphen_breaks_with_a_visible_hyphen() {
        let engine = engine();
        let width = engine.width("foo-", 1);
        assert_eq!(
            engine.split_to_fit("foo\u{00ad}bar", 1, width),
            Some(("foo-".to_string(), "bar".to_string()))
        );
    }

    #[test]
    fn ui_engine_width_fast_path_matches_glyph_sum_across_scales_and_specials() {
        let engine = engine();
        for text in [
            "ab",
            "hello world",
            "line one\nline two longer",
            "a\u{00a0}b",
            "a\u{200b}b",
            "  ",
            "",
        ] {
            for scale in [1, 2, 3] {
                let mut expected = 0;
                let cleaned: String = text
                    .chars()
                    .filter(|ch| !matches!(ch, '\u{200b}' | '\u{00ad}' | '\u{feff}'))
                    .map(|ch| if ch == '\u{00a0}' { ' ' } else { ch })
                    .collect();
                if !cleaned.is_empty() {
                    for line in cleaned.split('\n') {
                        if line.is_empty() {
                            continue;
                        }
                        let advances: i32 = line
                            .chars()
                            .map(|ch| (jawn_ui::text_size(&ch.to_string(), 1).0 + 1) * scale)
                            .sum();
                        expected = expected.max(advances - scale);
                    }
                }
                assert_eq!(
                    engine.width(text, scale),
                    expected,
                    "width({text:?}, {scale})"
                );
            }
        }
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

#[cfg(test)]
mod fallback_tests {
    use super::*;

    #[test]
    fn unknown_glyphs_report_fallback_and_keep_metrics() {
        let engine = engine();
        assert!(!engine.has_glyph('中'));
        assert!(engine.has_glyph('A'));
        let shaped = engine.shape("A中", 1);
        assert_eq!(shaped.len(), 2);
        assert!(!shaped[0].fallback);
        assert!(shaped[1].fallback);
        assert!(shaped.iter().all(|glyph| glyph.advance >= 6));
        assert_eq!(engine.width("A中", 1), 11);
    }
}
