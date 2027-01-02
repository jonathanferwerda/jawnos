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
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TextAlign {
    Left,
    Center,
    Right,
    /// Justified lines fill their bounds; layout distributes the extra width.
    Justify,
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
    /// Extra pixels after each space at scale 1 (CSS `word-spacing`).
    pub word_spacing: i32,
    /// Baseline-to-baseline step at scale 1; 0 keeps the default `LINE_STEP`.
    pub line_height: i32,
    /// Draw a line under each shaped line.
    pub underline: bool,
    /// Draw a line through the middle of each shaped line.
    pub strikethrough: bool,
    /// Draw a line above each shaped line.
    pub overline: bool,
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
            word_spacing: 0,
            line_height: 0,
            underline: false,
            strikethrough: false,
            overline: false,
        }
    }

    pub fn proportional(scale: i32) -> TextStyle {
        TextStyle {
            family: FontFamily::Proportional,
            scale: scale.max(1),
            align: TextAlign::Left,
            tracking: 0,
            word_spacing: 0,
            line_height: 0,
            underline: false,
            strikethrough: false,
            overline: false,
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

    pub fn with_word_spacing(mut self, word_spacing: i32) -> TextStyle {
        self.word_spacing = word_spacing;
        self
    }

    pub fn with_line_height(mut self, line_height: i32) -> TextStyle {
        self.line_height = line_height.max(0);
        self
    }

    pub fn with_underline(mut self, underline: bool) -> TextStyle {
        self.underline = underline;
        self
    }

    pub fn with_strikethrough(mut self, strikethrough: bool) -> TextStyle {
        self.strikethrough = strikethrough;
        self
    }

    pub fn with_overline(mut self, overline: bool) -> TextStyle {
        self.overline = overline;
        self
    }
}

fn line_step(style: &TextStyle) -> i32 {
    if style.line_height > 0 {
        style.line_height
    } else {
        LINE_STEP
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
    Macron,
    Breve,
    DotAbove,
    DoubleAcute,
    Caron,
}

fn accent_row(accent: Accent) -> u8 {
    let marks = match accent {
        Accent::Acute => "...#.",
        Accent::Grave => ".#...",
        Accent::Circumflex => "..#..",
        Accent::Diaeresis => ".#.#.",
        Accent::Tilde => ".##.#",
        Accent::Ring => ".###.",
        Accent::Macron => "####.",
        Accent::Breve => "#...#",
        Accent::DotAbove => "..#..",
        Accent::DoubleAcute => "#..#.",
        Accent::Caron => "#.#.#",
    };
    decode_pattern(marks)[0]
}

#[derive(Clone, Copy)]
enum Below {
    NoMark,
    Cedilla,
    Ogonek,
}

fn compose_rows(
    mut rows: [u8; 7],
    accent: Option<Accent>,
    below: Below,
    stroke: bool,
) -> [u8; 7] {
    let mut out = [0u8; 7];
    if let Some(accent) = accent {
        if rows[0] != 0 && rows[6] == 0 {
            out[0] = accent_row(accent);
            for i in 0..6 {
                out[i + 1] = rows[i];
            }
            rows = out;
        } else if rows[0] != 0 {
            // A descending base (j) keeps its tail; the mark replaces the dot.
            out = rows;
            out[0] = accent_row(accent);
            rows = out;
        } else {
            out = rows;
            out[0] |= accent_row(accent);
            rows = out;
        }
    }
    match below {
        Below::NoMark => {}
        Below::Cedilla => rows[6] |= 0b00100,
        Below::Ogonek => rows[6] |= 0b00010,
    }
    if stroke {
        rows[3] |= 0b11111;
    }
    rows
}

fn compose(base: char, accent: Option<Accent>, below: Below, stroke: bool) -> [u8; 7] {
    compose_rows(ascii_glyph(base), accent, below, stroke)
}

fn compose_accent(base: char, accent: Option<Accent>, cedilla: bool) -> [u8; 7] {
    compose(
        base,
        accent,
        if cedilla { Below::Cedilla } else { Below::NoMark },
        false,
    )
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

/// Latin Extended-A letters: base, accent, below-mark and stroke.
fn latin_ext_a_accented(ch: char) -> Option<(char, Option<Accent>, Below, bool)> {
    use Accent::*;
    use Below::*;
    Some(match ch {
        'Ā' => ('A', Some(Macron), NoMark, false),
        'ā' => ('a', Some(Macron), NoMark, false),
        'Ă' => ('A', Some(Breve), NoMark, false),
        'ă' => ('a', Some(Breve), NoMark, false),
        'Ą' => ('A', None, Ogonek, false),
        'ą' => ('a', None, Ogonek, false),
        'Ć' => ('C', Some(Acute), NoMark, false),
        'ć' => ('c', Some(Acute), NoMark, false),
        'Ĉ' => ('C', Some(Circumflex), NoMark, false),
        'ĉ' => ('c', Some(Circumflex), NoMark, false),
        'Ċ' => ('C', Some(DotAbove), NoMark, false),
        'ċ' => ('c', Some(DotAbove), NoMark, false),
        'Č' => ('C', Some(Caron), NoMark, false),
        'č' => ('c', Some(Caron), NoMark, false),
        'Ď' => ('D', Some(Caron), NoMark, false),
        'ď' => ('d', Some(Caron), NoMark, false),
        'Đ' => ('D', None, NoMark, true),
        'đ' => ('d', None, NoMark, true),
        'Ē' => ('E', Some(Macron), NoMark, false),
        'ē' => ('e', Some(Macron), NoMark, false),
        'Ĕ' => ('E', Some(Breve), NoMark, false),
        'ĕ' => ('e', Some(Breve), NoMark, false),
        'Ė' => ('E', Some(DotAbove), NoMark, false),
        'ė' => ('e', Some(DotAbove), NoMark, false),
        'Ę' => ('E', None, Ogonek, false),
        'ę' => ('e', None, Ogonek, false),
        'Ě' => ('E', Some(Caron), NoMark, false),
        'ě' => ('e', Some(Caron), NoMark, false),
        'Ĝ' => ('G', Some(Circumflex), NoMark, false),
        'ĝ' => ('g', Some(Circumflex), NoMark, false),
        'Ğ' => ('G', Some(Breve), NoMark, false),
        'ğ' => ('g', Some(Breve), NoMark, false),
        'Ġ' => ('G', Some(DotAbove), NoMark, false),
        'ġ' => ('g', Some(DotAbove), NoMark, false),
        'Ģ' => ('G', None, Cedilla, false),
        'ģ' => ('g', None, Cedilla, false),
        'Ĥ' => ('H', Some(Circumflex), NoMark, false),
        'ĥ' => ('h', Some(Circumflex), NoMark, false),
        'Ħ' => ('H', None, NoMark, true),
        'ħ' => ('h', None, NoMark, true),
        'Ĩ' => ('I', Some(Tilde), NoMark, false),
        'ĩ' => ('i', Some(Tilde), NoMark, false),
        'Ī' => ('I', Some(Macron), NoMark, false),
        'ī' => ('i', Some(Macron), NoMark, false),
        'Ĭ' => ('I', Some(Breve), NoMark, false),
        'ĭ' => ('i', Some(Breve), NoMark, false),
        'Į' => ('I', None, Ogonek, false),
        'į' => ('i', None, Ogonek, false),
        'İ' => ('I', Some(DotAbove), NoMark, false),
        'Ĵ' => ('J', Some(Circumflex), NoMark, false),
        'ĵ' => ('j', Some(Circumflex), NoMark, false),
        'Ķ' => ('K', None, Cedilla, false),
        'ķ' => ('k', None, Cedilla, false),
        'Ĺ' => ('L', Some(Acute), NoMark, false),
        'ĺ' => ('l', Some(Acute), NoMark, false),
        'Ļ' => ('L', None, Cedilla, false),
        'ļ' => ('l', None, Cedilla, false),
        'Ľ' => ('L', Some(Caron), NoMark, false),
        'ľ' => ('l', Some(Caron), NoMark, false),
        'Ł' => ('L', None, NoMark, true),
        'ł' => ('l', None, NoMark, true),
        'Ń' => ('N', Some(Acute), NoMark, false),
        'ń' => ('n', Some(Acute), NoMark, false),
        'Ņ' => ('N', None, Cedilla, false),
        'ņ' => ('n', None, Cedilla, false),
        'Ň' => ('N', Some(Caron), NoMark, false),
        'ň' => ('n', Some(Caron), NoMark, false),
        'Ŋ' => ('N', None, Ogonek, false),
        'ŋ' => ('n', None, Ogonek, false),
        'Ō' => ('O', Some(Macron), NoMark, false),
        'ō' => ('o', Some(Macron), NoMark, false),
        'Ŏ' => ('O', Some(Breve), NoMark, false),
        'ŏ' => ('o', Some(Breve), NoMark, false),
        'Ő' => ('O', Some(DoubleAcute), NoMark, false),
        'ő' => ('o', Some(DoubleAcute), NoMark, false),
        'Ŕ' => ('R', Some(Acute), NoMark, false),
        'ŕ' => ('r', Some(Acute), NoMark, false),
        'Ŗ' => ('R', None, Cedilla, false),
        'ŗ' => ('r', None, Cedilla, false),
        'Ř' => ('R', Some(Caron), NoMark, false),
        'ř' => ('r', Some(Caron), NoMark, false),
        'Ś' => ('S', Some(Acute), NoMark, false),
        'ś' => ('s', Some(Acute), NoMark, false),
        'Ŝ' => ('S', Some(Circumflex), NoMark, false),
        'ŝ' => ('s', Some(Circumflex), NoMark, false),
        'Ş' => ('S', None, Cedilla, false),
        'ş' => ('s', None, Cedilla, false),
        'Š' => ('S', Some(Caron), NoMark, false),
        'š' => ('s', Some(Caron), NoMark, false),
        'Ţ' => ('T', None, Cedilla, false),
        'ţ' => ('t', None, Cedilla, false),
        'Ť' => ('T', Some(Caron), NoMark, false),
        'ť' => ('t', Some(Caron), NoMark, false),
        'Ŧ' => ('T', None, NoMark, true),
        'ŧ' => ('t', None, NoMark, true),
        'Ũ' => ('U', Some(Tilde), NoMark, false),
        'ũ' => ('u', Some(Tilde), NoMark, false),
        'Ū' => ('U', Some(Macron), NoMark, false),
        'ū' => ('u', Some(Macron), NoMark, false),
        'Ŭ' => ('U', Some(Breve), NoMark, false),
        'ŭ' => ('u', Some(Breve), NoMark, false),
        'Ů' => ('U', Some(Ring), NoMark, false),
        'ů' => ('u', Some(Ring), NoMark, false),
        'Ű' => ('U', Some(DoubleAcute), NoMark, false),
        'ű' => ('u', Some(DoubleAcute), NoMark, false),
        'Ų' => ('U', None, Ogonek, false),
        'ų' => ('u', None, Ogonek, false),
        'Ŵ' => ('W', Some(Circumflex), NoMark, false),
        'ŵ' => ('w', Some(Circumflex), NoMark, false),
        'Ŷ' => ('Y', Some(Circumflex), NoMark, false),
        'ŷ' => ('y', Some(Circumflex), NoMark, false),
        'Ÿ' => ('Y', Some(Diaeresis), NoMark, false),
        'Ź' => ('Z', Some(Acute), NoMark, false),
        'ź' => ('z', Some(Acute), NoMark, false),
        'Ż' => ('Z', Some(DotAbove), NoMark, false),
        'ż' => ('z', Some(DotAbove), NoMark, false),
        'Ž' => ('Z', Some(Caron), NoMark, false),
        'ž' => ('z', Some(Caron), NoMark, false),
        _ => return None,
    })
}

/// Latin Extended-A letters with their own shapes (dotless i, ligatures, the
/// middle dot L, the long s and kra).
fn latin_ext_a_symbol(ch: char) -> Option<[u8; 7]> {
    let pattern = match ch {
        'ı' => "...../...../.##../..#../..#../.###./.....",
        'Ŀ' => "...../#..../#..../#.##./#..../#####/.....",
        'ŀ' => "...../...../#..../#.##./#..../#..../.....",
        'Ĳ' => "...../###.#/..#.#/..#.#/..#.#/..#.#/.##.#",
        'ĳ' => "...../...../.##.#/..#.#/..#.#/..#.#/..#.#",
        'Œ' => "...../.####/#.#../#.###/#.#../.####/.....",
        'œ' => "...../...../.####/#.#../#.##./.####/.....",
        'ŉ' => ".#.../...../###../#..#./#..#./#..#./.....",
        'ſ' => "...../...../.###./##.../..##./###../.....",
        'ĸ' => "#..../#..../#.#../##.../#.#../#..#./.....",
        _ => return None,
    };
    Some(decode_pattern(pattern))
}

/// Arrows and common mathematical operators (U+2190–U+22FF).
fn math_symbol(ch: char) -> Option<[u8; 7]> {
    let pattern = match ch {
        '\u{2190}' => "...../..#../.#.../#####/.#.../..#../.....",
        '\u{2192}' => "...../..#../...#./#####/...#./..#../.....",
        '\u{2191}' => "..#../.###./#.#.#/..#../..#../..#../.....",
        '\u{2193}' => "...../..#../..#../..#../#.#.#/.###./..#..",
        '\u{2194}' => "...../..#../.#.#./#####/.#.#./..#../.....",
        '\u{21d2}' => "...../..#..#/.#...#/####.#/.#...#/..#..#/.....",
        '\u{2200}' => "#####/.#.#./.#.#./#...#/#...#/#...#/.....",
        '\u{2202}' => "..##./.#..#/...#./..##./.#.#./#..#./.##..",
        '\u{2203}' => "#####/#..../####./#..../#..../#####/.....",
        '\u{2205}' => "...../.###./#..##/#.#.#/##..#/.###./.....",
        '\u{2207}' => "...../#####/#...#/#...#/.#.#./..#../.....",
        '\u{2208}' => "...../.###./#..../###../#..../.###./.....",
        '\u{2209}' => "...../.###./#.#.#/##.##/#.#.#/.###./.....",
        '\u{220b}' => "...../.###./....#/..###/....#/.###./.....",
        '\u{220f}' => "#####/#.#.#/#.#.#/#.#.#/#.#.#/#.#.#/.....",
        '\u{2211}' => "#####/#..../.#.../..#../.#.../#..../#####",
        '\u{2212}' => "...../...../...../#####/...../...../.....",
        '\u{2217}' => "...../..#../#.#.#/.###./#.#.#/..#../.....",
        '\u{221a}' => "....#/...#./..#../.#.#./#..#./...../.....",
        '\u{221d}' => "...../...../.##.#/#.##./...../...../.....",
        '\u{221e}' => "...../...../.#.#./#.#.#/.#.#./...../.....",
        '\u{2220}' => "....#/...#./..#../.#.../#####/...../.....",
        '\u{2227}' => "...../..#../..#../.#.#./.#.#./#...#/.....",
        '\u{2228}' => "...../#...#/#...#/.#.#./.#.#./..#../.....",
        '\u{2229}' => "...../.###./#...#/#...#/#...#/#...#/.....",
        '\u{222a}' => "...../#...#/#...#/#...#/#...#/.###./.....",
        '\u{222b}' => "..##./..#../..#../..#../..#../..#../.##..",
        '\u{2234}' => "...../...../..#../...../.#.#./#...#/.....",
        '\u{2235}' => "...../#...#/.#.#./...../..#../...../.....",
        '\u{223c}' => "...../...../...../.##.#/...../...../.....",
        '\u{2245}' => "...../.##.#/...../#####/...../#####/.....",
        '\u{2248}' => "...../...../.##.#/...../.##.#/...../.....",
        '\u{2260}' => "....#/####./..#../.####/#...../...../.....",
        '\u{2261}' => "...../#####/...../#####/...../#####/.....",
        '\u{2264}' => "...../...#./..#../.#.../####./...../.....",
        '\u{2265}' => "...../.#.../..#../...#./####./...../.....",
        '\u{2282}' => "...../.###./#..../#..../#..../.###./.....",
        '\u{2283}' => "...../.###./....#/....#/....#/.###./.....",
        '\u{2286}' => "...../.###./#..../#..../#..../.###./#####",
        '\u{2287}' => "...../.###./....#/....#/....#/.###./#####",
        '\u{2295}' => "...../.###./#.#.#/#####/#.#.#/.###./.....",
        '\u{2297}' => "...../.###./#.#.#/#.#.#/#.#.#/.###./.....",
        '\u{22a5}' => "...../..#../..#../..#../..#../#####/.....",
        '\u{22c5}' => "...../...../...../..#../...../...../.....",
        _ => return None,
    };
    Some(decode_pattern(pattern))
}

/// Cyrillic letters (Russian plus the common Ukrainian letters): shared
/// shapes reuse the Latin glyphs, diaereses compose, the rest have their own
/// 5x7 rows.
fn cyrillic_symbol(ch: char) -> Option<[u8; 7]> {
    let lookalike = match ch {
        'А' => Some('A'),
        'В' => Some('B'),
        'Е' => Some('E'),
        'К' => Some('K'),
        'М' => Some('M'),
        'Н' => Some('H'),
        'О' => Some('O'),
        'Р' => Some('P'),
        'С' => Some('C'),
        'Т' => Some('T'),
        'Х' => Some('X'),
        'У' => Some('Y'),
        'І' => Some('I'),
        'а' => Some('a'),
        'е' => Some('e'),
        'к' => Some('k'),
        'о' => Some('o'),
        'р' => Some('p'),
        'с' => Some('c'),
        'х' => Some('x'),
        'у' => Some('y'),
        'і' => Some('i'),
        'Ё' => {
            return Some(compose('E', Some(Accent::Diaeresis), Below::NoMark, false));
        }
        'ё' => {
            return Some(compose('e', Some(Accent::Diaeresis), Below::NoMark, false));
        }
        'Ї' => {
            return Some(compose('I', Some(Accent::Diaeresis), Below::NoMark, false));
        }
        'ї' => {
            return Some(compose('i', Some(Accent::Diaeresis), Below::NoMark, false));
        }
        _ => None,
    };
    if let Some(base) = lookalike {
        return Some(ascii_glyph(base));
    }
    let pattern = match ch {
        'Б' => "#####/#..../####./#...#/#...#/####./.....",
        'Г' => "####./#..../#..../#..../#..../#..../.....",
        'Д' => "..##./..##./.#.#./#..#./#..#./#####/#...#",
        'Ж' => "#.#.#/#.#.#/.#.#./..#../.#.#./#.#.#/#.#.#",
        'З' => ".###./...#./.##../...#./.###./...../.....",
        'И' => "#...#/#...#/#..##/#.#.#/##..#/#...#/.....",
        'Й' => ".#.#./#...#/#..##/#.#.#/##..#/#...#/.....",
        'Л' => "..##./.#.#./.#.#./#..#./#..#./#..#./.....",
        'П' => "#####/#...#/#...#/#...#/#...#/#...#/.....",
        'Ф' => "..#../.###./#.#.#/#.#.#/.###./..#../.....",
        'Ц' => "#...#/#...#/#...#/#...#/#...#/#####/....#",
        'Ч' => "#...#/#...#/#...#/.####/....#/....#/.....",
        'Ш' => "#.#.#/#.#.#/#.#.#/#.#.#/#.#.#/#####/.....",
        'Щ' => "#.#.#/#.#.#/#.#.#/#.#.#/#.#.#/#####/....#",
        'Ъ' => "#..../#..../####./#...#/#...#/####./.....",
        'Ы' => "#...#/#...#/##..#/#.#.#/#.#.#/##..#/.....",
        'Ь' => "#..../#..../#..../###../#..#./###../.....",
        'Э' => ".###./...#./.##.#/...#./.###./...../.....",
        'Ю' => "#..##/#.#.#/#.#.#/#####/#.#.#/#..##/.....",
        'Я' => ".####/#...#/#...#/.####/.#.#./#..#./.....",
        'Є' => "...../.####/#..../###../#..../.####/.....",
        'Ґ' => "...../####./#..../#..../#..../#..#./.....",
        'б' => "..##./.#.../.###./#..#./#..#./.###./.....",
        'в' => "...../...../###../#..#./###../###../.....",
        'г' => "...../...../#####/.#.../.#.../.#.../.....",
        'д' => "...../..#../.#.#./#..#./#..#./#####/#...#",
        'ж' => "...../...../#.#.#/#####/#.#.#/#.#.#/.....",
        'з' => "...../...../.###./...#./.##../.###./.....",
        'и' => "...../...../#...#/#..##/#.#.#/#...#/.....",
        'й' => "...../.#.#./#...#/#..##/#.#.#/#...#/.....",
        'л' => "...../...../..##./.#.#./.#.#./#..#./.....",
        'м' => "...../...../#...#/##.##/#.#.#/#...#/.....",
        'н' => "...../...../#..#./#..#./####./#..#./.....",
        'п' => "...../...../#####/#...#/#...#/#...#/.....",
        'т' => "...../...../#####/..#../..#../..#../.....",
        'ф' => "...../..#../.###./#.#.#/#.#.#/.###./..#..",
        'ц' => "...../...../#...#/#...#/#...#/#####/....#",
        'ч' => "...../...../#...#/#...#/.####/....#/.....",
        'ш' => "...../...../#.#.#/#.#.#/#.#.#/#####/.....",
        'щ' => "...../...../#.#.#/#.#.#/#.#.#/#####/....#",
        'ъ' => "...../...../#..../###../#..#./###../.....",
        'ы' => "...../...../#...#/##..#/#.#.#/##..#/.....",
        'ь' => "...../...../#..../###../#..#./###../.....",
        'э' => "...../...../.###./...#./.##.#/.###./.....",
        'ю' => "...../...../#..##/#.#.#/#####/#..##/.....",
        'я' => "...../...../.####/#...#/.####/.#..#/.....",
        'є' => "...../...../.###./#..../##.../.###./.....",
        'ґ' => "...../...../####./.#.../.#.../.#.#./.....",
        _ => return None,
    };
    Some(decode_pattern(pattern))
}

/// Greek letters carrying a tonos (acute) or dialytika (diaeresis).
fn greek_accented(ch: char) -> Option<(char, Accent)> {
    use Accent::*;
    Some(match ch {
        'Ά' => ('Α', Acute),
        'Έ' => ('Ε', Acute),
        'Ή' => ('Η', Acute),
        'Ί' => ('Ι', Acute),
        'Ό' => ('Ο', Acute),
        'Ύ' => ('Υ', Acute),
        'Ώ' => ('Ω', Acute),
        'Ϊ' => ('Ι', Diaeresis),
        'Ϋ' => ('Υ', Diaeresis),
        'ά' => ('α', Acute),
        'έ' => ('ε', Acute),
        'ή' => ('η', Acute),
        'ί' => ('ι', Acute),
        'ό' => ('ο', Acute),
        'ύ' => ('υ', Acute),
        'ώ' => ('ω', Acute),
        'ϊ' => ('ι', Diaeresis),
        'ϋ' => ('υ', Diaeresis),
        'ΐ' => ('ι', Diaeresis),
        'ΰ' => ('υ', Diaeresis),
        _ => return None,
    })
}

/// Greek and Coptic letters: shared shapes reuse the Latin glyphs, the rest
/// have their own 5x7 rows.
fn greek_symbol(ch: char) -> Option<[u8; 7]> {
    if let Some((base, accent)) = greek_accented(ch) {
        if let Some(rows) = greek_symbol(base) {
            return Some(compose_rows(rows, Some(accent), Below::NoMark, false));
        }
    }
    let lookalike = match ch {
        'Α' => Some('A'),
        'Β' => Some('B'),
        'Ε' => Some('E'),
        'Ζ' => Some('Z'),
        'Η' => Some('H'),
        'Ι' => Some('I'),
        'Κ' => Some('K'),
        'Μ' => Some('M'),
        'Ν' => Some('N'),
        'Ο' => Some('O'),
        'Ρ' => Some('P'),
        'Τ' => Some('T'),
        'Υ' => Some('Y'),
        'Χ' => Some('X'),
        'ο' => Some('o'),
        'ν' => Some('v'),
        _ => None,
    };
    if let Some(base) = lookalike {
        return Some(ascii_glyph(base));
    }
    let pattern = match ch {
        'Γ' => "####./#..../#..../#..../#..../#..../.....",
        'Δ' => "..#../.#.#./.#.#./#...#/#...#/#####/.....",
        'Θ' => "...../.###./#...#/#####/#...#/.###./.....",
        'Λ' => "..#../.#.#./.#.#./#...#/#...#/#...#/.....",
        'Ξ' => "...../#####/...../.###./...../#####/.....",
        'Π' => "...../#####/#...#/#...#/#...#/#...#/.....",
        'Σ' => "#####/#..../.#.../..#../.#.../#..../#####",
        'Φ' => "..#../.###./#.#.#/#.#.#/.###./..#../.....",
        'Ψ' => ".#.#./.#.#./.#.#./#####/..#../..#../.....",
        'Ω' => "...../.###./#...#/#...#/#...#/##.##/.....",
        'α' => "...../...../.###./#.#.#/#.#.#/.##.#/.....",
        'β' => "...../.##../#..#./###../#..#./#..#./.##..",
        'γ' => "...../...../#...#/#...#/.#.#./..#../..#..",
        'δ' => "..##./.#.../.###./#...#/#...#/.###./.....",
        'ε' => "...../...../.###./#..../.##../#..../.###.",
        'ζ' => "..##./.#.../..#../..#../..#../..#../..#..",
        'η' => "...../...../#..#./#..#./####./#..#./#..#.",
        'θ' => "...../.###./#...#/#####/#...#/.###./.....",
        'ι' => "...../...../..#../..#../..#../.###./.....",
        'κ' => "...../...../#..#./#.#../##.../#.#../#..#.",
        'λ' => "...../..#../.#.#./.#.#./#...#/#...#/.....",
        'μ' => "...../...../#..#./#..#./#..#./###../#....",
        'ξ' => "..##./.#.../..##./.#.../..##./.#.../..#..",
        'π' => "...../...../#####/.#.#./.#.#./.#.#./.....",
        'ρ' => "...../...../.##../#..#./#..#./.##../#....",
        'σ' => "...../...../####./#..#./#..#./.###./.....",
        'ς' => "...../...../.###./#..../#..../.###./..#..",
        'τ' => "...../...../#####/..#../..#../..#../.....",
        'υ' => "...../...../#...#/#...#/#...#/.###./.....",
        'φ' => "..#../.###./#.#.#/#.#.#/.###./..#../..#..",
        'χ' => "...../#...#/#...#/.#.#./..#../.#.#./#...#",
        'ψ' => "...../.#.#./.#.#./.#.#./.###./..#../..#..",
        'ω' => "...../...../.#.#./#.#.#/#.#.#/##.##/.....",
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
    if ('\u{0100}'..='\u{017f}').contains(&ch) {
        if let Some((base, accent, below, stroke)) = latin_ext_a_accented(ch) {
            return Some(compose(base, accent, below, stroke));
        }
        return latin_ext_a_symbol(ch);
    }
    if ('\u{0370}'..='\u{03ff}').contains(&ch) {
        return greek_symbol(ch);
    }
    if ('\u{0400}'..='\u{04ff}').contains(&ch) {
        return cyrillic_symbol(ch);
    }
    if ('\u{2190}'..='\u{22ff}').contains(&ch) {
        return math_symbol(ch);
    }
    punctuation_symbol(ch)
}

/// True when the built-in bitmap font has a dedicated shape for `ch`.
pub fn has_glyph(ch: char) -> bool {
    (' '..='~').contains(&ch) || special_rows(ch).is_some()
}

/// The tofu box painted for characters with no dedicated glyph.
fn fallback_glyph() -> [u8; 7] {
    decode_pattern("#####/#...#/#...#/#...#/#...#/#...#/#####")
}

/// Seven 5-bit rows for one character; unknown non-ASCII characters render as
/// a visible fallback box while unknown ASCII controls still use `?`.
pub fn glyph_rows(ch: char) -> [u8; 7] {
    if let Some(rows) = special_rows(ch) {
        return rows;
    }
    if (' '..='~').contains(&ch) {
        return ascii_glyph(ch);
    }
    fallback_glyph()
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
        x += base + style.tracking + if ch == ' ' { style.word_spacing } else { 0 };
        prev = Some(ch);
    }
    let count = glyphs.len() as i32;
    let width = if count == 0 {
        0
    } else {
        match style.family {
            FontFamily::Mono => {
                let spaces = glyphs.iter().filter(|glyph| glyph.ch == ' ').count() as i32;
                count * (GLYPH_ADVANCE + style.tracking) - 1 - style.tracking
                    + spaces * style.word_spacing
            }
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
    let height = ((lines.len() as i32 - 1) * line_step(style) + GLYPH_HEIGHT) * scale;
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
            TextAlign::Justify => 0,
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
        if line_px > 0 {
            let rules = [
                (style.overline, 0),
                (style.strikethrough, GLYPH_HEIGHT / 2),
                (style.underline, GLYPH_HEIGHT),
            ];
            for (enabled, offset) in rules {
                if !enabled {
                    continue;
                }
                let rect = Rect::new(
                    origin_x,
                    base_y + offset * scale,
                    line_px,
                    scale,
                )
                .intersect(bounds);
                if !rect.is_empty() {
                    target.fill_rect(rect, color);
                }
            }
        }
        base_y += line_step(style) * scale;
    }
}

/// Wrap `text` to `bounds.width` under `style` and draw each line inside
/// `bounds`, stepping by the style's line height and clipping to the bounds.
pub fn draw_text_wrapped<R: RenderTarget + ?Sized>(
    target: &mut R,
    bounds: Rect,
    text: &str,
    style: &TextStyle,
    color: Color,
) {
    if color.a == 0 || bounds.is_empty() || text.is_empty() {
        return;
    }
    let scale = style.scale.max(1);
    let step = line_step(style) * scale;
    let lines = wrap_text(text, style, bounds.width);
    for (index, line) in lines.iter().enumerate() {
        let top = bounds.y + index as i32 * step;
        if top >= bounds.y + bounds.height {
            break;
        }
        let line_bounds = Rect::new(
            bounds.x,
            top,
            bounds.width,
            bounds.height - (top - bounds.y),
        );
        draw_text_styled(target, line_bounds, line, style, color);
    }
}

/// True for a CJK ideograph or similar character where a line may break
/// between neighbouring characters.
fn is_cjk_char(ch: char) -> bool {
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

/// Split a paragraph into break units: whitespace collapses, a break is
/// allowed after a hyphen or between CJK ideographs, and the flag says the
/// unit is glued to the previous one (no space between them).
fn wrap_units(paragraph: &str) -> Vec<(String, bool)> {
    let mut normalized = Vec::new();
    let mut pending_space = false;
    for ch in paragraph.chars() {
        if ch.is_whitespace() {
            pending_space = !normalized.is_empty();
        } else {
            if pending_space {
                normalized.push(' ');
                pending_space = false;
            }
            normalized.push(ch);
        }
    }
    let mut units: Vec<(String, bool)> = Vec::new();
    let mut current = String::new();
    let mut glue = false;
    for (i, ch) in normalized.iter().copied().enumerate() {
        if ch == ' ' {
            if !current.is_empty() {
                units.push((std::mem::take(&mut current), glue));
            }
            glue = false;
            continue;
        }
        current.push(ch);
        let break_after = ch == '-'
            || normalized
                .get(i + 1)
                .map_or(false, |next| is_cjk_char(ch) && is_cjk_char(*next));
        if break_after {
            units.push((std::mem::take(&mut current), glue));
            glue = true;
        }
    }
    if !current.is_empty() {
        units.push((current, glue));
    }
    units
}

fn place_wrap_unit(
    unit: &str,
    line: &mut String,
    lines: &mut Vec<String>,
    style: &TextStyle,
    max_width: i32,
) {
    if max_width <= 0 || text_size_styled(unit, style).0 <= max_width {
        line.push_str(unit);
        return;
    }
    let mut chunk = String::new();
    for ch in unit.chars() {
        let mut trial = chunk.clone();
        trial.push(ch);
        if !chunk.is_empty() && text_size_styled(&trial, style).0 > max_width {
            lines.push(std::mem::replace(&mut chunk, String::new()));
        }
        chunk.push(ch);
    }
    line.push_str(&chunk);
}

/// Wrap `text` into lines that fit `max_width` under `style`. Whitespace
/// collapses to single spaces, explicit `\n` starts a new line, lines break
/// at spaces, after hyphens and between CJK ideographs, and a run wider than
/// `max_width` is hard-broken between characters.
pub fn wrap_text(text: &str, style: &TextStyle, max_width: i32) -> Vec<String> {
    if text.is_empty() {
        return Vec::new();
    }
    let mut lines = Vec::new();
    for paragraph in text.split('\n') {
        let units = wrap_units(paragraph);
        if units.is_empty() {
            lines.push(String::new());
            continue;
        }
        let mut line = String::new();
        for (unit, glue) in units {
            if line.is_empty() {
                place_wrap_unit(&unit, &mut line, &mut lines, style, max_width);
                continue;
            }
            let separator = if glue { "" } else { " " };
            let candidate = format!("{}{}{}", line, separator, unit);
            if max_width <= 0 || text_size_styled(&candidate, style).0 <= max_width {
                line = candidate;
            } else {
                lines.push(std::mem::take(&mut line));
                place_wrap_unit(&unit, &mut line, &mut lines, style, max_width);
            }
        }
        if !line.is_empty() {
            lines.push(line);
        }
    }
    lines
}

/// Fit `text`'s first line into `max_width` under `style`, appending an
/// ellipsis when it overflows. A width too small for the ellipsis (or a
/// non-positive width) returns an empty string.
pub fn ellipsize(text: &str, style: &TextStyle, max_width: i32) -> String {
    let first = text.split('\n').next().unwrap_or("");
    if max_width <= 0 {
        return String::new();
    }
    if text_size_styled(first, style).0 <= max_width {
        return first.to_string();
    }
    if text_size_styled("…", style).0 > max_width {
        return String::new();
    }
    let mut out = String::new();
    for ch in first.chars() {
        let mut trial = out.clone();
        trial.push(ch);
        trial.push('…');
        if text_size_styled(&trial, style).0 > max_width {
            break;
        }
        out.push(ch);
    }
    out.push('…');
    out
}

/// Measure `text` wrapped to `max_width` under `style`: the widest wrapped
/// line and the block height using the style's line step.
pub fn wrap_text_size(text: &str, style: &TextStyle, max_width: i32) -> (i32, i32) {
    let lines = wrap_text(text, style, max_width);
    if lines.is_empty() {
        return (0, 0);
    }
    let scale = style.scale.max(1);
    let width = lines
        .iter()
        .map(|line| text_size_styled(line, style).0)
        .max()
        .unwrap_or(0);
    let height = ((lines.len() as i32 - 1) * line_step(style) + GLYPH_HEIGHT) * scale;
    (width, height)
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
    fn word_spacing_widens_spaces_in_measure_and_draw() {
        let plain = TextStyle::mono(1);
        let spaced = plain.with_word_spacing(4);
        assert_eq!(text_size_styled("A B", &plain), (17, 7));
        assert_eq!(text_size_styled("A B", &spaced), (21, 7));
        let prop = TextStyle::proportional(1);
        let prop_spaced = prop.with_word_spacing(5);
        assert_eq!(
            text_size_styled("A B", &prop_spaced).0,
            text_size_styled("A B", &prop).0 + 5
        );
        let mut frame = FrameBuffer::new(40, 8);
        draw_text_styled(
            &mut frame,
            Rect::new(0, 0, 40, 8),
            "A B",
            &spaced,
            Color::WHITE,
        );
        let mut shifted = false;
        for y in 0..8 {
            for x in 15..22 {
                if frame.pixel(x, y) != Color::TRANSPARENT {
                    shifted = true;
                }
            }
        }
        assert!(shifted, "word spacing shifts the second word");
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
        let mut justify = FrameBuffer::new(20, 10);
        draw_text_styled(
            &mut justify,
            Rect::new(0, 0, 20, 10),
            "A",
            &style.with_align(TextAlign::Justify),
            Color::WHITE,
        );
        assert_eq!(inked_columns(&justify).0, left_min);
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
    fn unknown_characters_fall_back_to_a_box() {
        let prop = TextStyle::proportional(1);
        assert_eq!(glyph_rows('中'), fallback_glyph());
        assert_ne!(glyph_rows('中'), glyph_rows('?'));
        assert_eq!(text_size_styled("中", &prop).0, 5);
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
    fn underline_draws_a_line_under_the_text() {
        let plain = TextStyle::mono(1);
        let underline = plain.with_underline(true);
        let mut frame = FrameBuffer::new(8, 12);
        draw_text_styled(&mut frame, Rect::new(0, 0, 8, 12), "A", &plain, Color::WHITE);
        assert_eq!(frame.pixel(4, 7), Color::TRANSPARENT);
        let mut frame = FrameBuffer::new(8, 12);
        draw_text_styled(&mut frame, Rect::new(0, 0, 8, 12), "A", &underline, Color::WHITE);
        assert_eq!(frame.pixel(0, 7), Color::WHITE);
        assert_eq!(frame.pixel(4, 7), Color::WHITE);
        assert_eq!(frame.pixel(7, 7), Color::TRANSPARENT);
        let scaled = TextStyle::mono(2).with_underline(true);
        let mut frame = FrameBuffer::new(16, 20);
        draw_text_styled(&mut frame, Rect::new(0, 0, 16, 20), "A", &scaled, Color::WHITE);
        assert_eq!(frame.pixel(0, 14), Color::WHITE);
        assert_eq!(frame.pixel(0, 15), Color::WHITE);
    }

    #[test]
    fn strikethrough_and_overline_draw_text_lines() {
        let plain = TextStyle::mono(1);
        let mut frame = FrameBuffer::new(8, 8);
        draw_text_styled(&mut frame, Rect::new(0, 0, 8, 8), "O", &plain, Color::WHITE);
        assert_eq!(frame.pixel(1, 3), Color::TRANSPARENT);
        assert_eq!(frame.pixel(0, 0), Color::TRANSPARENT);
        let struck = plain.with_strikethrough(true);
        let mut frame = FrameBuffer::new(8, 8);
        draw_text_styled(&mut frame, Rect::new(0, 0, 8, 8), "O", &struck, Color::WHITE);
        assert_eq!(frame.pixel(1, 3), Color::WHITE);
        let overlined = plain.with_overline(true);
        let mut frame = FrameBuffer::new(8, 8);
        draw_text_styled(&mut frame, Rect::new(0, 0, 8, 8), "O", &overlined, Color::WHITE);
        assert_eq!(frame.pixel(0, 0), Color::WHITE);
        let scaled = TextStyle::mono(2).with_strikethrough(true);
        let mut frame = FrameBuffer::new(16, 16);
        draw_text_styled(&mut frame, Rect::new(0, 0, 16, 16), "O", &scaled, Color::WHITE);
        assert_eq!(frame.pixel(2, 6), Color::WHITE);
        assert_eq!(frame.pixel(2, 7), Color::WHITE);
    }

    #[test]
    fn line_height_changes_line_steps() {
        let style = TextStyle::mono(1).with_line_height(12);
        assert_eq!(text_size_styled("A\nB", &style), (5, 12 + 7));
        assert_eq!(text_size_styled("A\nB", &TextStyle::mono(1)), (5, 15));
        let mut frame = FrameBuffer::new(8, 24);
        draw_text_styled(&mut frame, Rect::new(0, 0, 8, 24), "A\nB", &style, Color::WHITE);
        assert_eq!(frame.pixel(0, 1), Color::WHITE);
        assert_eq!(frame.pixel(0, 7), Color::TRANSPARENT);
        assert_eq!(frame.pixel(0, 13), Color::WHITE);
        let scaled = TextStyle::mono(2).with_line_height(12);
        assert_eq!(text_size_styled("A\nB", &scaled).1, (12 + 7) * 2);
    }

    #[test]
    fn draw_text_wrapped_paints_lines_and_clips_to_bounds() {
        let style = TextStyle::mono(1);
        let mut frame = FrameBuffer::new(40, 20);
        draw_text_wrapped(&mut frame, Rect::new(0, 0, 30, 16), "one two", &style, Color::WHITE);
        assert_eq!(frame.pixel(1, 2), Color::WHITE);
        assert_eq!(frame.pixel(1, 9), Color::WHITE);
        let mut clipped = FrameBuffer::new(40, 20);
        draw_text_wrapped(&mut clipped, Rect::new(0, 0, 30, 8), "one two", &style, Color::WHITE);
        assert_eq!(clipped.pixel(1, 2), Color::WHITE);
        assert_eq!(clipped.pixel(1, 9), Color::TRANSPARENT);
    }

    #[test]
    fn wrap_text_size_measures_the_wrapped_block() {
        let style = TextStyle::mono(1);
        assert_eq!(wrap_text_size("", &style, 50), (0, 0));
        let (width, height) = wrap_text_size("one two three", &style, 50);
        assert_eq!(width, text_size_styled("one two", &style).0);
        assert_eq!(height, LINE_STEP + GLYPH_HEIGHT);
        assert_eq!(
            wrap_text_size("a\n\nb", &style, 50).1,
            2 * LINE_STEP + GLYPH_HEIGHT
        );
        let tall = style.with_line_height(12);
        assert_eq!(wrap_text_size("one two three", &tall, 50).1, 12 + GLYPH_HEIGHT);
        let broken = wrap_text_size("abcdefgh", &style, 20);
        assert_eq!(broken.0, text_size_styled("abc", &style).0);
        assert_eq!(broken.1, 2 * LINE_STEP + GLYPH_HEIGHT);
    }

    #[test]
    fn ellipsize_fits_text_to_width_with_ellipsis() {
        let style = TextStyle::mono(1);
        assert_eq!(ellipsize("hello", &style, 100), "hello");
        assert_eq!(ellipsize("hello", &style, 20), "he…");
        assert_eq!(ellipsize("hello", &style, 17), "he…");
        assert_eq!(ellipsize("hello", &style, 16), "h…");
        assert_eq!(ellipsize("hello", &style, 4), "");
        assert_eq!(ellipsize("hello\nworld", &style, 100), "hello");
        assert_eq!(ellipsize("", &style, 20), "");
        assert_eq!(ellipsize("hello", &TextStyle::mono(2), 35), "he…");
    }

    #[test]
    fn wrap_text_breaks_at_spaces_hyphens_and_cjk() {
        let style = TextStyle::mono(1);
        assert_eq!(wrap_text("", &style, 50), Vec::<String>::new());
        assert_eq!(wrap_text("one two three", &style, 50), vec!["one two", "three"]);
        assert_eq!(
            wrap_text("co-operate", &style, 45),
            vec!["co-", "operate"]
        );
        assert_eq!(wrap_text("中文字", &style, 12), vec!["中文", "字"]);
        assert_eq!(
            wrap_text("a\n\nb", &style, 50),
            vec!["a", "", "b"]
        );
        assert_eq!(wrap_text("  a   b  ", &style, 50), vec!["a b"]);
    }

    #[test]
    fn wrap_text_hard_breaks_long_words() {
        let style = TextStyle::mono(1);
        assert_eq!(
            wrap_text("abcdefgh", &style, 20),
            vec!["abc", "def", "gh"]
        );
        assert_eq!(
            wrap_text("one abcdefgh", &style, 20),
            vec!["one", "abc", "def", "gh"]
        );
    }

    #[test]
    fn greek_accented_glyphs_compose() {
        for ch in [
            'Ά', 'Έ', 'Ή', 'Ί', 'Ό', 'Ύ', 'Ώ', 'Ϊ', 'Ϋ', 'ά', 'έ', 'ή', 'ί', 'ό', 'ύ', 'ώ', 'ϊ', 'ϋ',
            'ΐ', 'ΰ',
        ] {
            assert_ne!(glyph_rows(ch), glyph_rows('?'), "{ch} has its own glyph");
        }
        assert_ne!(glyph_rows('ά'), glyph_rows('α'));
        assert_ne!(glyph_rows('ϊ'), glyph_rows('ί'));
        let prop = TextStyle::proportional(1);
        assert!(text_size_styled("Ελλάδα", &prop).0 > 0);
    }

    #[test]
    fn arrows_and_math_glyphs_have_shapes() {
        for ch in [
            '←', '→', '↑', '↓', '↔', '⇒', '∀', '∂', '∃', '∅', '∇', '∈', '∉', '∋', '∏', '∑', '−',
            '∗', '√', '∝', '∞', '∠', '∧', '∨', '∩', '∪', '∫', '∴', '∵', '∼', '≅', '≈', '≠', '≡',
            '≤', '≥', '⊂', '⊃', '⊆', '⊇', '⊕', '⊗', '⊥', '⋅',
        ] {
            assert_ne!(glyph_rows(ch), glyph_rows('?'), "{ch} has its own glyph");
        }
        assert_ne!(glyph_rows('→'), glyph_rows('>'));
        assert_ne!(glyph_rows('∞'), glyph_rows('8'));
        let prop = TextStyle::proportional(1);
        assert!(text_size_styled("a → b ≤ c", &prop).0 > 0);
    }

    #[test]
    fn cyrillic_glyphs_have_shapes() {
        for ch in [
            'А', 'Б', 'В', 'Г', 'Д', 'Е', 'Ё', 'Ж', 'З', 'И', 'Й', 'К', 'Л', 'М', 'Н', 'О', 'П', 'Р',
            'С', 'Т', 'У', 'Ф', 'Х', 'Ц', 'Ч', 'Ш', 'Щ', 'Ъ', 'Ы', 'Ь', 'Э', 'Ю', 'Я', 'а', 'б', 'в',
            'г', 'д', 'е', 'ё', 'ж', 'з', 'и', 'й', 'к', 'л', 'м', 'н', 'о', 'п', 'р', 'с', 'т', 'у',
            'ф', 'х', 'ц', 'ч', 'ш', 'щ', 'ъ', 'ы', 'ь', 'э', 'ю', 'я', 'Є', 'є', 'І', 'і', 'Ї', 'ї',
            'Ґ', 'ґ',
        ] {
            assert_ne!(glyph_rows(ch), glyph_rows('?'), "{ch} has its own glyph");
        }
        assert_ne!(glyph_rows('Б'), glyph_rows('B'));
        assert_ne!(glyph_rows('Ж'), glyph_rows('X'));
        assert_ne!(glyph_rows('Я'), glyph_rows('R'));
        assert_ne!(glyph_rows('ж'), glyph_rows('x'));
        assert_ne!(glyph_rows('я'), glyph_rows('r'));
        assert_ne!(glyph_rows('Ё'), glyph_rows('Е'));
        let prop = TextStyle::proportional(1);
        assert!(text_size_styled("Привет", &prop).0 > 0);
    }

    #[test]
    fn greek_glyphs_have_shapes() {
        for ch in [
            'Α', 'Β', 'Γ', 'Δ', 'Ε', 'Ζ', 'Η', 'Θ', 'Ι', 'Κ', 'Λ', 'Μ', 'Ν', 'Ξ', 'Ο', 'Π', 'Ρ', 'Σ',
            'Τ', 'Υ', 'Φ', 'Χ', 'Ψ', 'Ω', 'α', 'β', 'γ', 'δ', 'ε', 'ζ', 'η', 'θ', 'ι', 'κ', 'λ', 'μ',
            'ν', 'ξ', 'ο', 'π', 'ρ', 'σ', 'ς', 'τ', 'υ', 'φ', 'χ', 'ψ', 'ω',
        ] {
            assert_ne!(glyph_rows(ch), glyph_rows('?'), "{ch} has its own glyph");
        }
        assert_ne!(glyph_rows('Δ'), glyph_rows('A'));
        assert_ne!(glyph_rows('Ω'), glyph_rows('O'));
        assert_ne!(glyph_rows('λ'), glyph_rows('l'));
        let prop = TextStyle::proportional(1);
        assert!(text_size_styled("Ωμέγα", &prop).0 > 0);
    }

    #[test]
    fn latin_extended_a_glyphs_compose_and_shape() {
        for ch in [
            'Ā', 'ā', 'Ą', 'ą', 'Č', 'č', 'Đ', 'đ', 'Ğ', 'ğ', 'Ĩ', 'ĩ', 'İ', 'ı', 'Ĳ', 'ĳ',
            'Ł', 'ł', 'Ő', 'ő', 'Œ', 'œ', 'Ř', 'ř', 'Š', 'š', 'Ŧ', 'ŧ', 'Ű', 'ű', 'Ž', 'ž',
            'Ŋ', 'ŋ',
        ] {
            assert_ne!(glyph_rows(ch), glyph_rows('?'), "{ch} has its own glyph");
        }
        assert_ne!(glyph_rows('č'), glyph_rows('c'));
        assert_ne!(glyph_rows('Č'), glyph_rows('C'));
        assert_ne!(glyph_rows('ś'), glyph_rows('š'));
        assert_ne!(glyph_rows('ł'), glyph_rows('l'));
        assert_ne!(glyph_rows('Đ'), glyph_rows('D'));
        let prop = TextStyle::proportional(1);
        assert!(text_size_styled("Łódź", &prop).0 > 0);
        let mut frame = FrameBuffer::new(8, 8);
        draw_text_styled(&mut frame, Rect::new(0, 0, 8, 8), "ž", &prop, Color::WHITE);
        let (min, max) = inked_columns(&frame);
        assert!(max >= min);
    }

    #[test]
    fn latin1_symbols_have_distinct_glyphs() {
        for ch in ['¡', '£', '©', '¿', '×', '÷', 'Æ', 'æ', 'Ø', 'ø', 'Þ', 'þ', 'ß', '½'] {
            assert_ne!(glyph_rows(ch), glyph_rows('?'), "{ch} has its own glyph");
        }
        assert_ne!(glyph_rows('Ø'), glyph_rows('O'));
    }
}

#[cfg(test)]
mod fallback_glyph_tests {
    use super::*;

    #[test]
    fn unknown_non_ascii_glyphs_use_a_visible_fallback_box() {
        assert!(has_glyph('A'));
        assert!(!has_glyph('中'));
        assert_eq!(glyph_rows('中'), fallback_glyph());
        assert_ne!(fallback_glyph(), ascii_glyph('?'));
    }
}
