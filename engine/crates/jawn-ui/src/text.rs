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

/// Decode one `/`-separated 5x7 pattern into bit rows.
fn decode_pattern(pattern: &str) -> [u8; 7] {
    let mut rows = [0u8; 7];
    for (y, row) in pattern.split('/').enumerate() {
        if y >= rows.len() {
            break;
        }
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

/// Seven 5-bit rows for an ASCII character; unknown characters use `?`.
fn ascii_glyph(ch: char) -> [u8; 7] {
    let code = if (' '..='~').contains(&ch) {
        ch as usize - ' ' as usize
    } else {
        '?' as usize - ' ' as usize
    };
    decode_pattern(FONT[code])
}

#[derive(Clone, Copy)]
enum Accent {
    Acute,
    Grave,
    Circumflex,
    Diaeresis,
    Tilde,
    Ring,
}

fn accent_row(accent: Accent) -> u8 {
    let marks = match accent {
        Accent::Acute => "...#.",
        Accent::Grave => ".#...",
        Accent::Circumflex => "..#..",
        Accent::Diaeresis => ".#.#.",
        Accent::Tilde => ".##.#",
        Accent::Ring => ".###.",
    };
    decode_pattern(marks)[0]
}

fn compose_accent(base: char, accent: Option<Accent>, cedilla: bool) -> [u8; 7] {
    let mut rows = ascii_glyph(base);
    let mut out = [0u8; 7];
    if let Some(accent) = accent {
        if rows[0] != 0 {
            out[0] = accent_row(accent);
            for i in 0..6 {
                out[i + 1] = rows[i];
            }
        } else {
            out = rows;
            out[0] |= accent_row(accent);
        }
        rows = out;
    }
    if cedilla {
        rows[6] |= 0b00100;
    }
    rows
}

/// Latin-1 letters with a diacritic or ligature: base, accent, cedilla.
fn latin1_accented(ch: char) -> Option<(char, Option<Accent>, bool)> {
    use Accent::*;
    Some(match ch {
        'À' => ('A', Some(Grave), false),
        'Á' => ('A', Some(Acute), false),
        'Â' => ('A', Some(Circumflex), false),
        'Ã' => ('A', Some(Tilde), false),
        'Ä' => ('A', Some(Diaeresis), false),
        'Å' => ('A', Some(Ring), false),
        'Ç' => ('C', None, true),
        'È' => ('E', Some(Grave), false),
        'É' => ('E', Some(Acute), false),
        'Ê' => ('E', Some(Circumflex), false),
        'Ë' => ('E', Some(Diaeresis), false),
        'Ì' => ('I', Some(Grave), false),
        'Í' => ('I', Some(Acute), false),
        'Î' => ('I', Some(Circumflex), false),
        'Ï' => ('I', Some(Diaeresis), false),
        'Ñ' => ('N', Some(Tilde), false),
        'Ò' => ('O', Some(Grave), false),
        'Ó' => ('O', Some(Acute), false),
        'Ô' => ('O', Some(Circumflex), false),
        'Õ' => ('O', Some(Tilde), false),
        'Ö' => ('O', Some(Diaeresis), false),
        'Ù' => ('U', Some(Grave), false),
        'Ú' => ('U', Some(Acute), false),
        'Û' => ('U', Some(Circumflex), false),
        'Ü' => ('U', Some(Diaeresis), false),
        'Ý' => ('Y', Some(Acute), false),
        'à' => ('a', Some(Grave), false),
        'á' => ('a', Some(Acute), false),
        'â' => ('a', Some(Circumflex), false),
        'ã' => ('a', Some(Tilde), false),
        'ä' => ('a', Some(Diaeresis), false),
        'å' => ('a', Some(Ring), false),
        'ç' => ('c', None, true),
        'è' => ('e', Some(Grave), false),
        'é' => ('e', Some(Acute), false),
        'ê' => ('e', Some(Circumflex), false),
        'ë' => ('e', Some(Diaeresis), false),
        'ì' => ('i', Some(Grave), false),
        'í' => ('i', Some(Acute), false),
        'î' => ('i', Some(Circumflex), false),
        'ï' => ('i', Some(Diaeresis), false),
        'ñ' => ('n', Some(Tilde), false),
        'ò' => ('o', Some(Grave), false),
        'ó' => ('o', Some(Acute), false),
        'ô' => ('o', Some(Circumflex), false),
        'õ' => ('o', Some(Tilde), false),
        'ö' => ('o', Some(Diaeresis), false),
        'ù' => ('u', Some(Grave), false),
        'ú' => ('u', Some(Acute), false),
        'û' => ('u', Some(Circumflex), false),
        'ü' => ('u', Some(Diaeresis), false),
        'ý' => ('y', Some(Acute), false),
        'ÿ' => ('y', Some(Diaeresis), false),
        _ => return None,
    })
}

/// Latin-1 ligatures, straight letters and punctuation with their own shapes.
fn latin1_symbol(ch: char) -> Option<[u8; 7]> {
    let pattern = match ch {
        '\u{00a0}' | '\u{00ad}' => return Some([0u8; 7]),
        '¡' => "...../..#../..#../..#../..#../...../..#..",
        '¢' => "...../..#../.###./#.#../#.#../.###./..#..",
        '£' => "..##./.#..#/.#.../###../.#.../####./.....",
        '¤' => "...../..#../.#.#./#...#/.#.#./..#../.....",
        '¥' => "#...#/#...#/.#.#./#####/..#../#####/..#..",
        '¦' => "..#../..#../..#../...../..#../..#../..#..",
        '§' => "...../.###./#..../.###./...#./.###./.....",
        '¨' => "...../.#.#./...../...../...../...../.....",
        '©' => "...../.###./#...#/#.#.#/#...#/.###./.....",
        'ª' => "...../.###./#.#../.###./...../...../.....",
        '«' => "...../..#../.#..#/#..#./.#..#/..#../.....",
        '¬' => "...../...../#####/....#/...../...../.....",
        '®' => "...../.###./#.#.#/#.##./#.#.#/#...#/.###.",
        '¯' => "...../####./...../...../...../...../.....",
        '°' => "...../.##../#..#./.##../...../...../.....",
        '±' => "...../..#../#####/..#../...../#####/.....",
        '²' => "...../.###./...#./..#../.###./...../.....",
        '³' => "...../.###./...#./.###./...#./.###./.....",
        '´' => "...../..#../...../...../...../...../.....",
        'µ' => "...../...../#..#./#..#./#..#./###../#....",
        '¶' => "...../.####/##.##/.####/.##../..#../..#..",
        '·' => "...../...../..#../...../...../...../.....",
        '¸' => "...../...../...../...../...../..#../.#...",
        '¹' => "...../..#../.##../..#../.###./...../.....",
        'º' => "...../.###./#.#.#/.###./...../...../.....",
        '»' => "...../..#../#..#./.#..#/#..#./..#../.....",
        '¼' => "..#../.##.#/..#.#/.#..#/#..##/...#./..#.#",
        '½' => "..#../.##.#/..#.#/.#..#/#.###/....#/..###",
        '¾' => "..#../.##.#/..#.#/.#..#/#.###/...#./.###.",
        '¿' => "..#../...../..#../.#.../#...#/.#.#./.....",
        '×' => "...../#...#/.#.#./..#../.#.#./#...#/.....",
        '÷' => "...../..#../...../#####/...../..#../.....",
        'Æ' => "...../.####/#.#../####./#.#../#.#../.....",
        'æ' => "...../...../.##.#/#.#../.###./#.#../.##.#",
        'Ð' => "###../#..#./#..#./####./#..#./###../.....",
        'ð' => "...#./...#./.###./####./#..#./.###./.....",
        'Ø' => "...#./.##.#/#..##/#.#.#/##..#/.##../.....",
        'ø' => "...../...../.##.#/#..##/##..#/#.##./.....",
        'Þ' => "#..../#..../###../#..#./#..#./###../#....",
        'þ' => "#..../#..../###../#..#./#..#./###../#....",
        'ß' => "...../.###./#..#./###../#..#./#..#./.##..",
        _ => return None,
    };
    Some(decode_pattern(pattern))
}

/// General Punctuation and common currency signs (dashes, curly quotes,
/// ellipsis, bullets, daggers, primes, guillemets and the euro).
fn punctuation_symbol(ch: char) -> Option<[u8; 7]> {
    let pattern = match ch {
        '\u{2010}' | '\u{2011}' | '\u{2012}' => "...../...../...../####./...../...../.....",
        '\u{2013}' => "...../...../...../####./...../...../.....",
        '\u{2014}' | '\u{2015}' => "...../...../...../#####/...../...../.....",
        '\u{2018}' => "...../..#../.##../...../...../...../.....",
        '\u{2019}' => "...../.##../..#../...../...../...../.....",
        '\u{201a}' => "...../...../...../...../.##../..#../.....",
        '\u{201c}' => "...../.#.#./.#.#./...../...../...../.....",
        '\u{201d}' => "...../.#.#./#.#../...../...../...../.....",
        '\u{201e}' => "...../...../...../...../.#.#./#.#../.....",
        '\u{2020}' => "..#../..#../#####/..#../..#../..#../..#..",
        '\u{2021}' => "..#../#####/..#../#####/..#../..#../..#..",
        '\u{2022}' => "...../...../..#../.###./..#../...../.....",
        '\u{2026}' => "...../...../...../#.#.#/...../...../.....",
        '\u{2032}' => "...../..#../..#../.#.../...../...../.....",
        '\u{2033}' => "...../.#.#./.#.#./#.#../...../...../.....",
        '\u{2039}' => "...../...../..#../.#.../..#../...../.....",
        '\u{203a}' => "...../...../..#../...#./..#../...../.....",
        '\u{20ac}' => "..##./.#.../####./.#.../####./.#.../..##.",
        _ => return None,
    };
    Some(decode_pattern(pattern))
}

fn special_rows(ch: char) -> Option<[u8; 7]> {
    if ('\u{00a0}'..='\u{00ff}').contains(&ch) {
        if let Some((base, accent, cedilla)) = latin1_accented(ch) {
            return Some(compose_accent(base, accent, cedilla));
        }
        return latin1_symbol(ch);
    }
    punctuation_symbol(ch)
}

/// Seven 5-bit rows for one character; unknown characters render as `?`.
pub fn glyph_rows(ch: char) -> [u8; 7] {
    if let Some(rows) = special_rows(ch) {
        return rows;
    }
    ascii_glyph(ch)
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
        assert_eq!(text_size_styled("Ω", &prop), text_size_styled("?", &prop));
        assert_eq!(text_size_styled("é\nΩ", &prop).1, 15);
    }

    #[test]
    fn latin1_accented_letters_compose_and_draw() {
        assert_ne!(glyph_rows('é'), glyph_rows('?'));
        assert_ne!(glyph_rows('é'), glyph_rows('e'));
        assert_ne!(glyph_rows('ñ'), glyph_rows('n'));
        assert_ne!(glyph_rows('ñ'), glyph_rows('ä'));
        assert_ne!(glyph_rows('Ç'), glyph_rows('C'));
        assert_eq!(glyph_rows('\u{00a0}'), [0u8; 7]);
        assert_eq!(glyph_rows('\u{00ad}'), [0u8; 7]);
        let prop = TextStyle::proportional(1);
        assert!(text_size_styled("café", &prop).0 > text_size_styled("caf", &prop).0);
        let mut frame = FrameBuffer::new(8, 8);
        draw_text_styled(&mut frame, Rect::new(0, 0, 8, 8), "ñ", &prop, Color::WHITE);
        let (min, max) = inked_columns(&frame);
        assert!(max >= min);
    }

    #[test]
    fn punctuation_and_currency_glyphs_have_shapes() {
        for ch in [
            '\u{2013}', '\u{2014}', '\u{2018}', '\u{2019}', '\u{201c}', '\u{201d}', '\u{2020}',
            '\u{2022}', '\u{2026}', '\u{2032}', '\u{2039}', '\u{203a}', '\u{20ac}',
        ] {
            assert_ne!(glyph_rows(ch), glyph_rows('?'), "{ch} has its own glyph");
        }
        assert_ne!(glyph_rows('\u{2014}'), glyph_rows('-'));
        assert_ne!(glyph_rows('\u{201c}'), glyph_rows('"'));
        let prop = TextStyle::proportional(1);
        assert!(text_size_styled("\u{20ac}10", &prop).0 > text_size_styled("10", &prop).0);
    }

    #[test]
    fn latin1_symbols_have_distinct_glyphs() {
        for ch in ['¡', '£', '©', '¿', '×', '÷', 'Æ', 'æ', 'Ø', 'ø', 'Þ', 'þ', 'ß', '½'] {
            assert_ne!(glyph_rows(ch), glyph_rows('?'), "{ch} has its own glyph");
        }
        assert_ne!(glyph_rows('Ø'), glyph_rows('O'));
    }
}
