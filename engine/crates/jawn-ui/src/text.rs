//! Dependency-free bitmap text rasterization.
//!
//! The glyph data is a 5x7 cell font (public-domain X11 misc fixed glyphs,
//! ASCII 32..=126). `FontFamily::Mono` keeps the fixed cell layout and is the
//! default; `FontFamily::Proportional` trims each glyph to its ink and adds a
//! small kerning table. `TextStyle` carries family, scale, alignment and
//! tracking, with one shaping routine shared by measurement and drawing.
//! Glyphs are painted as horizontal runs through the normal `RenderTarget`
//! seam, so the CPU fallback and the wgpu backend both get text without a font
//! shaper dependency. Lines split on `\n`.

use crate::geometry::Rect;
use crate::pixel::Color;
use crate::renderer::RenderTarget;

pub const GLYPH_WIDTH: i32 = 5;
pub const GLYPH_HEIGHT: i32 = 7;
pub const GLYPH_ADVANCE: i32 = 6;
pub const LINE_STEP: i32 = 8;

/// Advance of a blank cell in the proportional family.
const SPACE_ADVANCE: i32 = 3;

/// A built-in font family selected from the same 5x7 glyph data.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FontFamily {
    /// Fixed 5px cell advance; the default and the first slice's layout.
    Mono,
    /// Trimmed glyph ink with a 1px gap and small kerning pairs.
    Proportional,
}

impl Default for FontFamily {
    fn default() -> Self {
        FontFamily::Mono
    }
}

/// Horizontal placement of each shaped line inside its bounds.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TextAlign {
    Left,
    Center,
    Right,
}

impl Default for TextAlign {
    fn default() -> Self {
        TextAlign::Left
    }
}

/// Font selection and shaping options for text.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TextStyle {
    pub family: FontFamily,
    pub scale: i32,
    pub align: TextAlign,
    /// Extra pixels between glyphs at scale 1.
    pub tracking: i32,
}

impl Default for TextStyle {
    fn default() -> Self {
        TextStyle::mono(1)
    }
}

impl TextStyle {
    pub fn mono(scale: i32) -> TextStyle {
        TextStyle {
            family: FontFamily::Mono,
            scale: scale.max(1),
            align: TextAlign::Left,
            tracking: 0,
        }
    }

    pub fn proportional(scale: i32) -> TextStyle {
        TextStyle {
            family: FontFamily::Proportional,
            scale: scale.max(1),
            align: TextAlign::Left,
            tracking: 0,
        }
    }

    pub fn with_align(mut self, align: TextAlign) -> TextStyle {
        self.align = align;
        self
    }

    pub fn with_tracking(mut self, tracking: i32) -> TextStyle {
        self.tracking = tracking;
        self
    }
}

/// Printable ASCII 32..=126, seven `/`-separated 5-pixel rows per glyph.
const FONT: [&str; 95] = [
    "...../...../...../...../...../...../.....", // ' '
    "..#../..#../..#../..#../...../..#../.....", // '!'
    ".#.#./.#.#./.#.#./...../...../...../.....", // '"'
    "...../.#.#./#####/.#.#./#####/.#.#./.....", // '#'
    "...../.###./#.#../.###./..#.#/.###./.....", // '$'
    "#..../#..#./..#../.#.../#..#./...#./.....", // '%'
    "...../.#.../#.#../.#.../#.#../.#.#./.....", // '&'
    "..#../..#../..#../...../...../...../.....", // "'"
    "..#../.#.../.#.../.#.../.#.../..#../.....", // '('
    ".#.../..#../..#../..#../..#../.#.../.....", // ')'
    "...../.#.#./..#../.###./..#../.#.#./.....", // '*'
    "...../..#../..#../#####/..#../..#../.....", // '+'
    "...../...../...../...../..##./..#../.#...", // ','
    "...../...../...../####./...../...../.....", // '-'
    "...../...../...../...../.##../.##../.....", // '.'
    "...../...#./..#../.#.../#..../...../.....", // '/'
    "..#../.#.#./.#.#./.#.#./.#.#./..#../.....", // '0'
    "..#../.##../..#../..#../..#../.###./.....", // '1'
    ".##../#..#./...#./..#../.#.../####./.....", // '2'
    "####./...#./.##../...#./#..#./.##../.....", // '3'
    "..#../.##../#.#../####./..#../..#../.....", // '4'
    "####./#..../###../...#./#..#./.##../.....", // '5'
    ".##../#..../###../#..#./#..#./.##../.....", // '6'
    "####./...#./..#../..#../.#.../.#.../.....", // '7'
    ".##../#..#./.##../#..#./#..#./.##../.....", // '8'
    ".##../#..#./#..#./.###./...#./.##../.....", // '9'
    "...../.##../.##../...../.##../.##../.....", // ':'
    "...../.##../.##../...../.##../.#.../#....", // ';'
    "...../...#./..#../.#.../..#../...#./.....", // '<'
    "...../...../####./...../####./...../.....", // '='
    "...../.#.../..#../...#./..#../.#.../.....", // '>'
    "..#../.#.#./...#./..#../...../..#../.....", // '?'
    ".##../#..#./#.##./#.##./#..../.##../.....", // '@'
    ".##../#..#./#..#./####./#..#./#..#./.....", // 'A'
    "###../#..#./###../#..#./#..#./###../.....", // 'B'
    ".##../#..#./#..../#..../#..#./.##../.....", // 'C'
    "###../#..#./#..#./#..#./#..#./###../.....", // 'D'
    "####./#..../###../#..../#..../####./.....", // 'E'
    "####./#..../###../#..../#..../#..../.....", // 'F'
    ".##../#..#./#..../#.##./#..#./.###./.....", // 'G'
    "#..#./#..#./####./#..#./#..#./#..#./.....", // 'H'
    ".###./..#../..#../..#../..#../.###./.....", // 'I'
    "...#./...#./...#./...#./#..#./.##../.....", // 'J'
    "#..#./#.#../##.../##.../#.#../#..#./.....", // 'K'
    "#..../#..../#..../#..../#..../####./.....", // 'L'
    "#..#./####./####./#..#./#..#./#..#./.....", // 'M'
    "#..#./##.#./##.#./#.##./#.##./#..#./.....", // 'N'
    ".##../#..#./#..#./#..#./#..#./.##../.....", // 'O'
    "###../#..#./#..#./###../#..../#..../.....", // 'P'
    ".##../#..#./#..#./#..#./##.#./.##../...#.", // 'Q'
    "###../#..#./#..#./###../#.#../#..#./.....", // 'R'
    ".##../#..#./.#.../..#../#..#./.##../.....", // 'S'
    ".###./..#../..#../..#../..#../..#../.....", // 'T'
    "#..#./#..#./#..#./#..#./#..#./.##../.....", // 'U'
    "#..#./#..#./#..#./#..#./.##../.##../.....", // 'V'
    "#..#./#..#./#..#./####./####./#..#./.....", // 'W'
    "#..#./#..#./.##../.##../#..#./#..#./.....", // 'X'
    ".#.#./.#.#./.#.#./..#../..#../..#../.....", // 'Y'
    "####./...#./..#../.#.../#..../####./.....", // 'Z'
    ".###./.#.../.#.../.#.../.#.../.###./.....", // '['
    "...../#..../.#.../..#../...#./...../.....", // '\\'
    ".###./...#./...#./...#./...#./.###./.....", // ']'
    "..#../.#.#./...../...../...../...../.....", // '^'
    "...../...../...../...../...../####./.....", // '_'
    ".#.../..#../...../...../...../...../.....", // '`'
    "...../...../.###./#..#./#.##./.#.#./.....", // 'a'
    "#..../#..../###../#..#./#..#./###../.....", // 'b'
    "...../...../.##../#..../#..../.##../.....", // 'c'
    "...#./...#./.###./#..#./#..#./.###./.....", // 'd'
    "...../...../.##../#.##./##.../.##../.....", // 'e'
    "..#../.#.#./.#.../###../.#.../.#.../.....", // 'f'
    "...../...../.###./#..#./.##../#..../.###.", // 'g'
    "#..../#..../###../#..#./#..#./#..#./.....", // 'h'
    "..#../...../.##../..#../..#../.###./.....", // 'i'
    "...#./...../...#./...#./...#./.#.#./..#..", // 'j'
    "#..../#..../#.#../##.../#.#../#..#./.....", // 'k'
    ".##../..#../..#../..#../..#../.###./.....", // 'l'
    "...../...../#.#../####./#..#./#..#./.....", // 'm'
    "...../...../###../#..#./#..#./#..#./.....", // 'n'
    "...../...../.##../#..#./#..#./.##../.....", // 'o'
    "...../...../###../#..#./#..#./###../#....", // 'p'
    "...../...../.###./#..#./#..#./.###./...#.", // 'q'
    "...../...../###../#..#./#..../#..../.....", // 'r'
    "...../...../.###./##.../..##./###../.....", // 's'
    ".#.../.#.../###../.#.../.#.../..##./.....", // 't'
    "...../...../#..#./#..#./#..#./.###./.....", // 'u'
    "...../...../.#.#./.#.#./.#.#./..#../.....", // 'v'
    "...../...../#..#./#..#./####./####./.....", // 'w'
    "...../...../#..#./.##../.##../#..#./.....", // 'x'
    "...../...../#..#./#..#./.#.#./..#../.#...", // 'y'
    "...../...../####./..#../.#.../####./.....", // 'z'
    "...#./..#../.##../..#../..#../...#./.....", // '{'
    "..#../..#../..#../..#../..#../..#../.....", // '|'
    ".#.../..#../..##./..#../..#../.#.../.....", // '}'
    ".#.#./#.#../...../...../...../...../.....", // '~'
];

/// Seven 5-bit rows for one character; unknown characters render as `?`.
pub fn glyph_rows(ch: char) -> [u8; 7] {
    let code = if (' '..='~').contains(&ch) {
        ch as usize - ' ' as usize
    } else {
        '?' as usize - ' ' as usize
    };
    let mut rows = [0u8; 7];
    for (y, row) in FONT[code].split('/').enumerate() {
        let mut bits = 0u8;
        for (x, byte) in row.bytes().enumerate() {
            if byte == b'#' && x < GLYPH_WIDTH as usize {
                bits |= 1 << (4 - x);
            }
        }
        rows[y] = bits;
    }
    rows
}

/// (first inked column, inked width) for one glyph.
fn glyph_ink(ch: char) -> (i32, i32) {
    let rows = glyph_rows(ch);
    let mut min = GLYPH_WIDTH;
    let mut max = -1;
    for bits in rows {
        for col in 0..GLYPH_WIDTH {
            if bits & (1 << (4 - col)) != 0 {
                min = min.min(col);
                max = max.max(col);
            }
        }
    }
    if max < min {
        (0, 0)
    } else {
        (min, max - min + 1)
    }
}

/// A small kerning table for the proportional family.
fn kerning(prev: char, next: char) -> i32 {
    match (prev, next) {
        ('A', 'V') | ('A', 'T') | ('T', 'o') | ('V', 'A') | ('W', 'A') => -1,
        _ => 0,
    }
}

struct ShapedGlyph {
    ch: char,
    x: i32,
    shift: i32,
    ink: i32,
}

/// Shape one line (no `\n`): glyph x positions and the line's pixel width.
fn shape_line(line: &str, style: &TextStyle) -> (Vec<ShapedGlyph>, i32) {
    let mut glyphs = Vec::new();
    let mut x = 0i32;
    let mut prev: Option<char> = None;
    for ch in line.chars() {
        let (min_col, ink) = glyph_ink(ch);
        if style.family == FontFamily::Proportional {
            if let Some(prev) = prev {
                x += kerning(prev, ch);
            }
        }
        let shift = match style.family {
            FontFamily::Mono => 0,
            FontFamily::Proportional => min_col,
        };
        glyphs.push(ShapedGlyph {
            ch,
            x,
            shift,
            ink,
        });
        let base = match style.family {
            FontFamily::Mono => GLYPH_ADVANCE,
            FontFamily::Proportional => {
                if ink == 0 {
                    SPACE_ADVANCE
                } else {
                    ink + 1
                }
            }
        };
        x += base + style.tracking;
        prev = Some(ch);
    }
    let count = glyphs.len() as i32;
    let width = if count == 0 {
        0
    } else {
        match style.family {
            FontFamily::Mono => count * (GLYPH_ADVANCE + style.tracking) - 1 - style.tracking,
            FontFamily::Proportional => glyphs
                .iter()
                .map(|glyph| glyph.x + glyph.ink)
                .max()
                .unwrap_or(0)
                .max(0),
        }
    };
    (glyphs, width)
}

/// Pixel width and height of `text` at `scale` (minimum 1) in the mono font.
pub fn text_size(text: &str, scale: i32) -> (i32, i32) {
    text_size_styled(text, &TextStyle::mono(scale))
}

/// Pixel width and height of `text` under a shaping style.
pub fn text_size_styled(text: &str, style: &TextStyle) -> (i32, i32) {
    if text.is_empty() {
        return (0, 0);
    }
    let scale = style.scale.max(1);
    let lines: Vec<&str> = text.split('\n').collect();
    let max_width = lines
        .iter()
        .map(|line| shape_line(line, style).1)
        .max()
        .unwrap_or(0);
    let height = ((lines.len() as i32 - 1) * LINE_STEP + GLYPH_HEIGHT) * scale;
    (max_width * scale, height)
}

/// Draw `text` at the top-left of `bounds`, clipped to `bounds`.
pub fn draw_text<R: RenderTarget + ?Sized>(
    target: &mut R,
    bounds: Rect,
    text: &str,
    scale: i32,
    color: Color,
) {
    draw_text_styled(target, bounds, text, &TextStyle::mono(scale), color);
}

/// Draw shaped `text` clipped to `bounds` with the style's family, scale and
/// per-line alignment.
pub fn draw_text_styled<R: RenderTarget + ?Sized>(
    target: &mut R,
    bounds: Rect,
    text: &str,
    style: &TextStyle,
    color: Color,
) {
    if color.a == 0 || bounds.is_empty() {
        return;
    }
    let scale = style.scale.max(1);
    let mut base_y = bounds.y;
    for line in text.split('\n') {
        let (glyphs, line_width) = shape_line(line, style);
        let line_px = line_width * scale;
        let align_offset = match style.align {
            TextAlign::Left => 0,
            TextAlign::Center => (bounds.width - line_px) / 2,
            TextAlign::Right => bounds.width - line_px,
        };
        let origin_x = bounds.x + align_offset.max(0);
        for glyph in &glyphs {
            let rows = glyph_rows(glyph.ch);
            let glyph_x = origin_x + glyph.x * scale;
            for (row, bits) in rows.iter().enumerate() {
                let py = base_y + row as i32 * scale;
                let mut col = 0;
                while col < GLYPH_WIDTH {
                    if bits & (1 << (4 - col)) == 0 {
                        col += 1;
                        continue;
                    }
                    let start = col;
                    while col < GLYPH_WIDTH && bits & (1 << (4 - col)) != 0 {
                        col += 1;
                    }
                    let rect = Rect::new(
                        glyph_x + (start - glyph.shift) * scale,
                        py,
                        (col - start) * scale,
                        scale,
                    )
                    .intersect(bounds);
                    if !rect.is_empty() {
                        target.fill_rect(rect, color);
                    }
                }
            }
        }
        base_y += LINE_STEP * scale;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::pixel::FrameBuffer;

    #[test]
    fn glyph_data_decodes_a_known_letter() {
        let a = glyph_rows('A');
        // Row 1 of A is "#..#." -> bits 4 and 1 set.
        assert_eq!(a[1], 0b10010);
        assert_eq!(glyph_rows('?'), glyph_rows('?'));
        assert_ne!(glyph_rows('A'), glyph_rows('B'));
    }

    #[test]
    fn text_size_counts_advance_and_lines() {
        assert_eq!(text_size("", 1), (0, 0));
        assert_eq!(text_size("A", 1), (5, 7));
        assert_eq!(text_size("AB", 1), (11, 7));
        assert_eq!(text_size("AB", 2), (22, 14));
        assert_eq!(text_size("A\nB", 1), (5, 15));
    }

    #[test]
    fn draw_text_paints_inside_bounds_and_clips() {
        let mut frame = FrameBuffer::new(8, 8);
        draw_text(&mut frame, Rect::new(0, 0, 8, 8), "A", 1, Color::WHITE);
        // Row 1, column 0 of A.
        assert_eq!(frame.pixel(0, 1), Color::WHITE);
        assert_eq!(frame.pixel(4, 0), Color::TRANSPARENT);

        let mut clipped = FrameBuffer::new(4, 4);
        draw_text(
            &mut clipped,
            Rect::new(0, 0, 4, 4),
            "A",
            1,
            Color::WHITE,
        );
        assert_eq!(clipped.pixel(3, 0), Color::TRANSPARENT);
    }

    #[test]
    fn scale_doubles_glyph_pixels() {
        let mut frame = FrameBuffer::new(16, 16);
        draw_text(&mut frame, Rect::new(0, 0, 16, 16), "A", 2, Color::WHITE);
        assert_eq!(frame.pixel(0, 2), Color::WHITE);
        assert_eq!(frame.pixel(1, 3), Color::WHITE);
        assert_eq!(frame.pixel(2, 2), Color::TRANSPARENT);
    }

    fn inked_columns(frame: &FrameBuffer) -> (i32, i32) {
        let mut min = frame.width() as i32;
        let mut max = -1;
        for y in 0..frame.height() as i32 {
            for x in 0..frame.width() as i32 {
                if frame.pixel(x, y) != Color::TRANSPARENT {
                    min = min.min(x);
                    max = max.max(x);
                }
            }
        }
        (min, max)
    }

    #[test]
    fn proportional_measures_narrow_glyphs_narrower() {
        let mono = TextStyle::mono(1);
        let prop = TextStyle::proportional(1);
        assert!(text_size_styled("i", &prop).0 < text_size_styled("i", &mono).0);
        assert!(text_size_styled("i", &prop).0 < text_size_styled("W", &prop).0);
        assert!(text_size_styled("Hello", &prop).0 < text_size_styled("Hello", &mono).0);
    }

    #[test]
    fn mono_default_matches_the_legacy_metrics() {
        for (text, scale) in [("", 1), ("A", 1), ("AB", 1), ("AB", 2), ("A\nB", 1)] {
            assert_eq!(
                text_size_styled(text, &TextStyle::mono(scale)),
                text_size(text, scale)
            );
        }
        assert_eq!(text_size_styled("AB", &TextStyle::mono(1).with_tracking(2)), (13, 7));
    }

    #[test]
    fn proportional_kerning_narrows_a_pair() {
        let prop = TextStyle::proportional(1);
        assert_eq!(
            text_size_styled("AV", &prop).0 + 1,
            text_size_styled("AA", &prop).0
        );
    }

    #[test]
    fn alignment_offsets_each_line_inside_bounds() {
        let style = TextStyle::proportional(1);
        let width = text_size_styled("A", &style).0;
        let mut left = FrameBuffer::new(20, 10);
        let mut center = FrameBuffer::new(20, 10);
        let mut right = FrameBuffer::new(20, 10);
        draw_text_styled(&mut left, Rect::new(0, 0, 20, 10), "A", &style, Color::WHITE);
        draw_text_styled(
            &mut center,
            Rect::new(0, 0, 20, 10),
            "A",
            &style.clone().with_align(TextAlign::Center),
            Color::WHITE,
        );
        draw_text_styled(
            &mut right,
            Rect::new(0, 0, 20, 10),
            "A",
            &style.with_align(TextAlign::Right),
            Color::WHITE,
        );
        let (left_min, _) = inked_columns(&left);
        let (center_min, _) = inked_columns(&center);
        let (right_min, _) = inked_columns(&right);
        assert_eq!(left_min, 0);
        assert_eq!(center_min, left_min + (20 - width) / 2);
        assert_eq!(right_min, left_min + 20 - width);
    }

    #[test]
    fn measure_matches_the_drawn_extents() {
        let style = TextStyle::proportional(1);
        let (width, height) = text_size_styled("Hello", &style);
        let mut frame = FrameBuffer::new(80, 20);
        draw_text_styled(&mut frame, Rect::new(0, 0, 80, 20), "Hello", &style, Color::WHITE);
        let (min_x, max_x) = inked_columns(&frame);
        assert_eq!(min_x, 0);
        assert_eq!(max_x + 1, width);
        assert_eq!(height, 7);
    }

    #[test]
    fn unknown_characters_fall_back_to_question_mark() {
        let prop = TextStyle::proportional(1);
        assert_eq!(text_size_styled("é", &prop), text_size_styled("?", &prop));
        assert_eq!(text_size_styled("é\nΩ", &prop).1, 15);
    }
}
