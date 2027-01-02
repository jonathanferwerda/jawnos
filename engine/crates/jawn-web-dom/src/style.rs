//! Computed style and the CSS cascade for the first jawn-web slice.
//!
//! The style model covers the properties layout needs first: `display`,
//! `color`, `background`/`background-color`, `font-size`, `text-align`,
//! `margin`/`padding`/`border` (shorthand and sides), `width` (pixels or a
//! percentage of the containing block), `min-width`/`max-width`, `height` and
//! the flexbox subset (`flex-direction`, `flex-wrap`, `justify-content`,
//! `align-items`, `gap`, `flex-grow`/`flex-shrink`/`flex-basis` and the `flex`
//! shorthand), plus `float` and `clear`. Inheritance covers `color`,
//! `font-size` (as a text scale) and `text-align`.

use jawn_ui::{Color, Cursor, TextAlign, GLYPH_HEIGHT};

use jawn_web_text::bidi::{Direction, UnicodeBidi};
use crate::css::{parse_declarations, Declaration, PseudoElement, StyleSheet};
use jawn_web_text::html::Element;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Display {
    Block,
    Inline,
    /// An inline-level block box laid out as an atomic item on a line.
    InlineBlock,
    None,
    /// A block-level flex container (`flex` and `inline-flex` share this).
    Flex,
    /// A block-level grid container (`grid` and `inline-grid` share this).
    Grid,
    /// `display: contents`: the element generates no box; its children participate in layout.
    Contents,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum FlexDirection {
    Row,
    RowReverse,
    Column,
    ColumnReverse,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum FlexWrap {
    NoWrap,
    Wrap,
    WrapReverse,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum JustifyContent {
    FlexStart,
    FlexEnd,
    Center,
    SpaceBetween,
    SpaceAround,
    SpaceEvenly,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AlignItems {
    Stretch,
    FlexStart,
    FlexEnd,
    Center,
}

/// Horizontal alignment of a grid item inside its cell (`justify-items`/
/// `justify-self`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum JustifyItems {
    Start,
    End,
    Center,
    Stretch,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum TextTransform {
    #[default]
    None,
    Uppercase,
    Lowercase,
    Capitalize,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum VerticalAlign {
    #[default]
    Baseline,
    Top,
    Middle,
    Bottom,
    /// Vertical offset in pixels: positive raises the box, negative lowers it.
    Length(i32),
    /// Vertical offset as a percentage of the line box: positive raises it.
    Percent(i32),
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum WhiteSpace {
    #[default]
    Normal,
    Nowrap,
    /// Preserve spaces and line feeds; never wrap.
    Pre,
    /// Preserve spaces and line feeds; wrap at preserved spaces.
    PreWrap,
    /// Collapse spaces like `normal`, but keep line feeds.
    PreLine,
}

/// `visibility`: the box keeps its layout space but is not painted.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Visibility {
    #[default]
    Visible,
    Hidden,
}

/// How words may break inside a line: `normal`, `overflow-wrap: break-word`
/// (break an overlong word) or `word-break: break-all`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum WordBreak {
    #[default]
    Normal,
    BreakWord,
    BreakAll,
}

/// The `line-height` property: `normal`, a unitless multiplier or a length.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum LineHeight {
    #[default]
    Normal,
    /// Unitless multiplier in hundredths (150 = 1.5).
    Factor(i32),
    /// Absolute length in pixels.
    Px(i32),
}

/// The `list-style-type` marker drawn before a list item.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum ListStyle {
    #[default]
    Disc,
    Decimal,
    None,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum TextDecorationStyle {
    #[default]
    Solid,
    Double,
    Dotted,
    Dashed,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct TextDecoration {
    pub underline: bool,
    pub line_through: bool,
    pub overline: bool,
    pub style: TextDecorationStyle,
    pub color: Option<Color>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum BoxSizing {
    #[default]
    ContentBox,
    BorderBox,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Position {
    #[default]
    Static,
    Relative,
    Absolute,
    Fixed,
    Sticky,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Overflow {
    #[default]
    Visible,
    /// Clip content; scrollable programmatically with no scrollbar.
    Hidden,
    /// Clip content without establishing a scroll container.
    Clip,
    /// Clip content and always show a scrollbar.
    Scroll,
    /// Clip content and show a scrollbar only when content overflows.
    Auto,
}

/// How clipped inline text that overflows its line is represented.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum TextOverflow {
    #[default]
    Clip,
    Ellipsis,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum BorderStyle {
    #[default]
    Solid,
    Dashed,
    Dotted,
    None,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum FloatSide {
    #[default]
    None,
    Left,
    Right,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Clear {
    #[default]
    None,
    Left,
    Right,
    Both,
}

/// One side of a `grid-column`/`grid-row` placement: an explicit grid line
/// (1-based; negative counts from the end), an explicit `span N`, or `auto`.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum GridLine {
    #[default]
    Auto,
    Line(i32),
    Span(i32),
}

/// A grid item's placement from `grid-column`/`grid-row` and their longhands.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct GridItemPlacement {
    pub column_start: GridLine,
    pub column_end: GridLine,
    pub row_start: GridLine,
    pub row_end: GridLine,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Edges {
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
    pub left: i32,
}

/// A linear length: pixels, a percentage of the containing block, and `em`/
/// `rem` contributions stored in hundredths of the font size.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct LinearLength {
    pub px: i32,
    pub percent: i32,
    pub em: i32,
    pub rem: i32,
}

/// A CSS length as declared: pixels, a percentage of the containing block's
/// content width, a `calc()` combination, `min()`/`max()`/`clamp()` over linear
/// arguments, or an `em`/`rem` length (hundredths of the font size).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Length {
    Px(i32),
    Percent(i32),
    Calc { px: i32, percent: i32 },
    CalcEm { px: i32, percent: i32, em: i32, rem: i32 },
    Min(LinearLength, LinearLength),
    Max(LinearLength, LinearLength),
    Clamp(LinearLength, LinearLength, LinearLength),
    Em(i32),
    Rem(i32),
}

/// A parsed `grid-template-areas` map: cell area-name hashes (0 = empty) in
/// row-major order, bounded to `MAX_GRID_TRACKS` rows and columns.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct GridAreas {
    cells: [u32; MAX_GRID_TRACKS * MAX_GRID_TRACKS],
    rows: u8,
    cols: u8,
}

impl Default for GridAreas {
    fn default() -> GridAreas {
        GridAreas {
            cells: [0; MAX_GRID_TRACKS * MAX_GRID_TRACKS],
            rows: 0,
            cols: 0,
        }
    }
}

impl GridAreas {
    pub fn rows(&self) -> usize {
        self.rows as usize
    }

    pub fn cols(&self) -> usize {
        self.cols as usize
    }

    pub fn is_empty(&self) -> bool {
        self.rows == 0 || self.cols == 0
    }

    pub fn cell(&self, row: usize, col: usize) -> u32 {
        if row < self.rows() && col < self.cols() {
            self.cells[row * MAX_GRID_TRACKS + col]
        } else {
            0
        }
    }

    /// The bounding rectangle of the cells named by `hash` as
    /// `(start_row, start_col, row_span, col_span)`.
    pub fn area_bounds(&self, hash: u32) -> Option<(usize, usize, usize, usize)> {
        if hash == 0 || self.is_empty() {
            return None;
        }
        let mut found = false;
        let mut min_r = usize::MAX;
        let mut max_r = 0usize;
        let mut min_c = usize::MAX;
        let mut max_c = 0usize;
        for row in 0..self.rows() {
            for col in 0..self.cols() {
                if self.cell(row, col) == hash {
                    found = true;
                    min_r = min_r.min(row);
                    max_r = max_r.max(row);
                    min_c = min_c.min(col);
                    max_c = max_c.max(col);
                }
            }
        }
        if !found {
            return None;
        }
        Some((min_r, min_c, max_r - min_r + 1, max_c - min_c + 1))
    }
}

/// One track of a `grid-template-*` list: a fixed length, a percentage of the
/// grid's content box, a flexible share (`fr`, stored in hundredths) or an
/// automatic track sized from its items.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum GridTrack {
    Auto,
    Px(i32),
    Percent(i32),
    Fr(i32),
    AutoFit(i32),
}

impl Default for GridTrack {
    fn default() -> GridTrack {
        GridTrack::Auto
    }
}

/// Most explicit grid tracks one template keeps; deeper templates are cut so
/// `ComputedStyle` stays a small `Copy` value.
pub const MAX_GRID_TRACKS: usize = 8;

/// A parsed `grid-template-columns` / `grid-template-rows` list.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct GridTemplate {
    tracks: [GridTrack; MAX_GRID_TRACKS],
    count: usize,
}

impl Default for GridTemplate {
    fn default() -> GridTemplate {
        GridTemplate {
            tracks: [GridTrack::Auto; MAX_GRID_TRACKS],
            count: 0,
        }
    }
}

impl GridTemplate {
    pub fn from_tracks(tracks: &[GridTrack]) -> GridTemplate {
        let mut template = GridTemplate::default();
        for track in tracks.iter().take(MAX_GRID_TRACKS) {
            template.tracks[template.count] = *track;
            template.count += 1;
        }
        template
    }

    pub fn tracks(&self) -> &[GridTrack] {
        &self.tracks[..self.count]
    }

    pub fn is_empty(&self) -> bool {
        self.count == 0
    }
}

/// Parse a `grid-template-columns`/`grid-template-rows` value into tracks,
/// expanding `repeat(N, <track>)` and cutting at `MAX_GRID_TRACKS`. `none`
/// clears the template; an unknown track makes the whole value unknown.
fn parse_grid_track(token: &str) -> Option<GridTrack> {
    let token = token.trim();
    if token == "auto" {
        return Some(GridTrack::Auto);
    }
    if let Some(fr) = token.strip_suffix("fr") {
        let factor = fr.trim().parse::<f32>().ok()?;
        if !factor.is_finite() || factor <= 0.0 {
            return None;
        }
        return Some(GridTrack::Fr((factor * 100.0).round() as i32));
    }
    match parse_length_unit(token)? {
        Length::Px(px) => Some(GridTrack::Px(px)),
        Length::Percent(pct) => Some(GridTrack::Percent(pct)),
        Length::Calc { px, percent } if percent == 0 => Some(GridTrack::Px(px)),
        Length::Calc { px, percent } if px == 0 => Some(GridTrack::Percent(percent)),
        _ => None,
    }
}

pub fn parse_grid_template(value: &str) -> Option<GridTemplate> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    if value.eq_ignore_ascii_case("none") {
        return Some(GridTemplate::default());
    }
    let mut tokens: Vec<String> = Vec::new();
    let lower = value.to_ascii_lowercase();
    let mut rest = lower.as_str();
    while let Some(start) = rest.find("repeat(") {
        let prefix = rest[..start].split_whitespace();
        tokens.extend(prefix.map(str::to_string));
        let after = &rest[start + "repeat(".len()..];
        let end = after.find(')')?;
        let inside = &after[..end];
        let (count_text, track_text) = inside.split_once(',')?;
        let count_label = count_text.trim();
        let auto_fit = count_label.eq_ignore_ascii_case("auto-fit")
            || count_label.eq_ignore_ascii_case("auto-fill");
        let count: usize = if auto_fit {
            1
        } else {
            count_label.parse().ok()?
        };
        let track = track_text.trim();
        if count == 0 || count > MAX_GRID_TRACKS {
            return None;
        }
        for _ in 0..count {
            if auto_fit {
                tokens.push(format!("autofit:{track}"));
            } else {
                tokens.push(track.to_string());
            }
        }
        rest = &after[end + 1..];
        if tokens.len() > MAX_GRID_TRACKS * 4 {
            break;
        }
    }
    tokens.extend(rest.split_whitespace().map(str::to_string));
    let mut normalized: Vec<String> = Vec::new();
    let mut pending: Option<String> = None;
    for token in tokens {
        if let Some(mut buffer) = pending.take() {
            buffer.push(' ');
            buffer.push_str(&token);
            if buffer.ends_with(')') {
                normalized.push(buffer);
            } else {
                pending = Some(buffer);
            }
        } else if token.starts_with("minmax(") && !token.ends_with(')') {
            pending = Some(token);
        } else {
            normalized.push(token);
        }
    }
    if let Some(buffer) = pending {
        normalized.push(buffer);
    }
    let tokens = normalized;
    let mut tracks: Vec<GridTrack> = Vec::new();
    for token in tokens {
        if tracks.len() >= MAX_GRID_TRACKS {
            break;
        }
        let track = if let Some(rest) = token.strip_prefix("autofit:") {
            match parse_grid_track(rest)? {
                GridTrack::Px(px) => GridTrack::AutoFit(px),
                other => other,
            }
        } else if let Some(inner) = token
            .strip_prefix("minmax(")
            .and_then(|rest| rest.strip_suffix(')'))
        {
            let (_, max) = inner.split_once(',')?;
            parse_grid_track(max.trim())?
        } else {
            parse_grid_track(&token)?
        };
        tracks.push(track);
    }
    if tracks.is_empty() {
        return None;
    }
    Some(GridTemplate::from_tracks(&tracks))
}

/// Parse one `grid-column`/`grid-row` component: `auto`, `span N` or a line.
fn parse_grid_line(value: &str) -> Option<GridLine> {
    let lower = value.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return None;
    }
    if lower == "auto" {
        return Some(GridLine::Auto);
    }
    if let Some(rest) = lower.strip_prefix("span") {
        let rest = rest.trim();
        let count = if rest.is_empty() {
            1
        } else {
            rest.parse::<i32>().ok()?
        };
        if count < 1 {
            return None;
        }
        return Some(GridLine::Span(count.min(MAX_GRID_TRACKS as i32)));
    }
    let line = lower.parse::<i32>().ok()?;
    if line == 0 {
        return None;
    }
    Some(GridLine::Line(line))
}

/// Apply `grid-column` (`column = true`) or `grid-row`: `<start> [/ <end>]`.
fn apply_grid_placement(style: &mut ComputedStyle, value: &str, column: bool) {
    let parts: Vec<&str> = value.split('/').collect();
    if parts.is_empty() || parts.len() > 2 {
        return;
    }
    let start = match parse_grid_line(parts[0]) {
        Some(line) => line,
        None => return,
    };
    let end = if parts.len() == 2 {
        match parse_grid_line(parts[1]) {
            Some(line) => line,
            None => return,
        }
    } else {
        GridLine::Auto
    };
    if column {
        style.grid_item.column_start = start;
        style.grid_item.column_end = end;
    } else {
        style.grid_item.row_start = start;
        style.grid_item.row_end = end;
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum FontFamily {
    Mono,
    Proportional,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum FontStyle {
    Normal,
    Italic,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum GridAutoFlow {
    Row,
    Column,
    DenseRow,
    DenseColumn,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct TextShadow {
    pub dx: i32,
    pub dy: i32,
    pub blur: i32,
    pub color: Color,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct BoxShadow {
    pub dx: i32,
    pub dy: i32,
    pub blur: i32,
    pub spread: i32,
    pub color: Color,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct GradientStop {
    pub offset: i32,
    pub color: Color,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct LinearGradient {
    pub horizontal: bool,
    pub stops: [Option<GradientStop>; 4],
    pub count: u8,
}

const MAX_CONTENT: usize = 256;

/// The literal text from a `content: "..."` declaration, fixed-size so
/// `ComputedStyle` stays `Copy`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ContentString {
    len: u8,
    bytes: [u8; MAX_CONTENT],
}

/// Hash only the used bytes; the fixed 256-byte buffer is nearly always empty
/// and the incremental style digest hashes every reused node's style (job
/// 00001393). Equal strings have equal `len` and bytes, so they hash equal.
impl std::hash::Hash for ContentString {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        self.len.hash(state);
        self.bytes[..self.len as usize].hash(state);
    }
}

impl Default for ContentString {
    fn default() -> ContentString {
        ContentString::EMPTY
    }
}

impl ContentString {
    pub const EMPTY: ContentString = ContentString {
        len: 0,
        bytes: [0; MAX_CONTENT],
    };

    pub fn set(&mut self, text: &str) {
        // `len` is a u8 over a 256-byte buffer: storing 256 wrapped to 0
        // (empty) and >256 silently kept the previous value. Always
        // overwrite, truncating to 255 bytes at a char boundary.
        let mut take = text.len().min(MAX_CONTENT - 1);
        while take > 0 && !text.is_char_boundary(take) {
            take -= 1;
        }
        self.bytes[..take].copy_from_slice(&text.as_bytes()[..take]);
        self.len = take as u8;
    }

    pub fn as_str(&self) -> &str {
        std::str::from_utf8(&self.bytes[..self.len as usize]).unwrap_or("")
    }
}

const MAX_CUSTOM_PROPERTIES: usize = 64;
const MAX_CUSTOM_NAME: usize = 32;
const MAX_CUSTOM_VALUE: usize = 96;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct CustomProperty {
    name_len: u8,
    name: [u8; MAX_CUSTOM_NAME],
    value_len: u8,
    value: [u8; MAX_CUSTOM_VALUE],
}

/// Hash only the used name/value bytes (job 00001393).
impl std::hash::Hash for CustomProperty {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        self.name_len.hash(state);
        self.name[..self.name_len as usize].hash(state);
        self.value_len.hash(state);
        self.value[..self.value_len as usize].hash(state);
    }
}

impl CustomProperty {
    const EMPTY: CustomProperty = CustomProperty {
        name_len: 0,
        name: [0; MAX_CUSTOM_NAME],
        value_len: 0,
        value: [0; MAX_CUSTOM_VALUE],
    };

    fn name(&self) -> &str {
        std::str::from_utf8(&self.name[..self.name_len as usize]).unwrap_or("")
    }

    fn value(&self) -> &str {
        std::str::from_utf8(&self.value[..self.value_len as usize]).unwrap_or("")
    }
}

/// Custom properties (`--name: value`) carried on a computed style and
/// inherited to descendants; fixed-size so `ComputedStyle` stays `Copy`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct CustomProperties {
    entries: [Option<CustomProperty>; MAX_CUSTOM_PROPERTIES],
    /// Round-robin victim for an overflowed store, so adding two new local
    /// properties never overwrites the one added just before it.
    next_victim: u8,
}

/// Hash only the occupied slots: the 64-slot fixed array is almost always
/// empty and hashing every slot would dominate the incremental style digest
/// (job 00001393). Equal values hash equal because their entries match.
impl std::hash::Hash for CustomProperties {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        for slot in &self.entries {
            if let Some(entry) = slot {
                entry.hash(state);
            }
        }
    }
}

impl CustomProperties {
    pub const fn new() -> CustomProperties {
        CustomProperties {
            entries: [None; MAX_CUSTOM_PROPERTIES],
            next_victim: 0,
        }
    }

    pub fn get(&self, name: &str) -> Option<&str> {
        self.entries
            .iter()
            .flatten()
            .find(|entry| entry.name() == name)
            .map(CustomProperty::value)
    }

    /// Every `--name: value` pair in slot order, for `getComputedStyle`.
    pub fn iter(&self) -> impl Iterator<Item = (&str, &str)> + '_ {
        self.entries
            .iter()
            .flatten()
            .map(|entry| (entry.name(), entry.value()))
    }

    pub fn set(&mut self, name: &str, value: &str) {
        if name.is_empty() || name.len() > MAX_CUSTOM_NAME || value.len() > MAX_CUSTOM_VALUE {
            return;
        }
        let mut entry = CustomProperty::EMPTY;
        entry.name[..name.len()].copy_from_slice(name.as_bytes());
        entry.name_len = name.len() as u8;
        entry.value[..value.len()].copy_from_slice(value.as_bytes());
        entry.value_len = value.len() as u8;
        for slot in &mut self.entries {
            if slot.map_or(false, |existing| existing.name() == name) {
                *slot = Some(entry);
                return;
            }
            if slot.is_none() {
                *slot = Some(entry);
                return;
            }
        }
        let index = (self.next_victim as usize) % MAX_CUSTOM_PROPERTIES;
        self.entries[index] = Some(entry);
        self.next_victim = ((index + 1) % MAX_CUSTOM_PROPERTIES) as u8;
    }
}

fn resolve_env_functions(input: &str) -> String {
    if !input.contains("env(") {
        return input.to_string();
    }
    let mut out = String::with_capacity(input.len());
    let mut rest = input;
    while let Some(start) = rest.find("env(") {
        out.push_str(&rest[..start]);
        let after = &rest[start + 4..];
        let Some(end) = find_matching_paren(after) else {
            out.push_str(&rest[start..]);
            return out;
        };
        let inner = &after[..end];
        let parts = split_css_top_level(inner, &[',']);
        let name = parts.first().map(|part| part.trim()).unwrap_or("");
        // The fallback is everything after the first top-level comma and
        // may itself contain commas and nested env() calls.
        let fallback = if parts.len() > 1 {
            let joined = parts[1..]
                .iter()
                .map(|part| part.trim())
                .collect::<Vec<_>>()
                .join(",");
            if joined.is_empty() {
                None
            } else {
                Some(joined)
            }
        } else {
            None
        };
        // Only the exact environment variables this engine defines (as
        // 0px) may ignore a fallback; a prefix match would swallow e.g.
        // env(safe-area-inset-foo, 20px).
        let known_length = matches!(
            name,
            "safe-area-inset-top"
                | "safe-area-inset-right"
                | "safe-area-inset-bottom"
                | "safe-area-inset-left"
                | "titlebar-area-x"
                | "titlebar-area-y"
                | "titlebar-area-width"
                | "titlebar-area-height"
                | "keyboard-inset-width"
                | "keyboard-inset-height"
        );
        if known_length {
            out.push_str("0px");
        } else if let Some(fallback) = fallback {
            out.push_str(&resolve_env_functions(&fallback));
        } else {
            out.push_str("env(");
            out.push_str(inner);
            out.push(')');
        }
        rest = &after[end + 1..];
    }
    out.push_str(rest);
    out
}

pub fn resolve_custom_properties(value: &str, custom: &CustomProperties) -> String {
    // Shared expansion budget: the depth cap alone does not bound a
    // branching value such as `--a: var(--b) var(--b) ...` (96-byte custom
    // values can hold ~9 refs), whose substitution tree grows as
    // refs^depth. Page CSS must not be able to hang/OOM the host by
    // fan-out, so total var() substitutions per resolution are capped;
    // legitimate themes need a handful.
    let mut budget: usize = 1024;
    resolve_custom_properties_depth(value, custom, 0, &mut budget)
}

fn resolve_custom_properties_depth(
    value: &str,
    custom: &CustomProperties,
    depth: usize,
    budget: &mut usize,
) -> String {
    let value = resolve_env_functions(value);
    if !value.contains("var(") || depth >= 16 {
        return value;
    }
    let mut out = String::with_capacity(value.len());
    let mut rest = value.as_str();
    while let Some(start) = rest.find("var(") {
        out.push_str(&rest[..start]);
        let after = &rest[start + 4..];
        let Some(end) = find_matching_paren(after) else {
            out.push_str(&rest[start..]);
            return out;
        };
        let inner = &after[..end];
        if *budget == 0 {
            out.push_str(&rest[start..]);
            return out;
        }
        *budget -= 1;
        let (name, fallback) = match inner.split_once(',') {
            Some((name, fallback)) => (name.trim(), Some(fallback.trim())),
            None => (inner.trim(), None),
        };
        let resolved = match custom.get(name) {
            // A custom property may itself name another var() (the house theme
            // sets --jawnos-corner: var(--corner_radius, 12px)), so resolve the
            // substituted value too, as Qt WebEngine and WebKit do.
            Some(value) => resolve_custom_properties_depth(value, custom, depth + 1, budget),
            None => fallback
                .map(|fallback| resolve_custom_properties_depth(fallback, custom, depth + 1, budget))
                .unwrap_or_default(),
        };
        out.push_str(&resolved);
        rest = &after[end + 1..];
    }
    out.push_str(rest);
    out
}

fn find_matching_paren(text: &str) -> Option<usize> {
    let mut depth = 0usize;
    for (index, ch) in text.char_indices() {
        match ch {
            '(' => depth += 1,
            ')' => {
                if depth == 0 {
                    return Some(index);
                }
                depth -= 1;
            }
            _ => {}
        }
    }
    None
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum BackgroundSize {
    #[default]
    Auto,
    Cover,
    Contain,
    Explicit {
        width: Option<Length>,
        height: Option<Length>,
    },
}

/// `object-fit` for replaced elements (images, canvases, video).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum ObjectFit {
    #[default]
    Fill,
    Contain,
    Cover,
    None,
    ScaleDown,
}

/// `background-clip`: which box the background colour fills.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum BackgroundClip {
    #[default]
    BorderBox,
    PaddingBox,
    ContentBox,
}

/// `tab-size`: spaces count or fixed pixel width for a tab stop.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TabSize {
    Spaces(i32),
    Pixels(i32),
}

impl Default for TabSize {
    fn default() -> TabSize {
        TabSize::Spaces(8)
    }
}

/// `hyphens`: `manual` keeps soft-hyphen break points, `none` ignores them.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum Hyphens {
    #[default]
    Manual,
    None,
}

/// Most CSS animations tracked on one element. The Manager's window effects
/// use one motion per window; two covers a base rule plus a modifier.
pub const MAX_CSS_ANIMATIONS: usize = 2;
/// Longest `animation-name` kept (the longest Manager keyframe is 26 bytes).
pub const MAX_ANIMATION_NAME: usize = 40;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AnimationName {
    bytes: [u8; MAX_ANIMATION_NAME],
    len: u8,
}

/// Hash only the used bytes (job 00001393).
impl std::hash::Hash for AnimationName {
    fn hash<H: std::hash::Hasher>(&self, state: &mut H) {
        self.len.hash(state);
        self.bytes[..self.len as usize].hash(state);
    }
}

impl AnimationName {
    pub const NONE: AnimationName = AnimationName {
        bytes: [0; MAX_ANIMATION_NAME],
        len: 0,
    };

    pub fn new(name: &str) -> AnimationName {
        let trimmed = name.trim();
        if trimmed.eq_ignore_ascii_case("none") {
            return AnimationName::NONE;
        }
        let mut out = AnimationName::NONE;
        let mut len = 0usize;
        for ch in trimmed.chars() {
            if len + ch.len_utf8() > MAX_ANIMATION_NAME {
                break;
            }
            let mut buf = [0u8; 4];
            let encoded = ch.encode_utf8(&mut buf).as_bytes();
            out.bytes[len..len + encoded.len()].copy_from_slice(encoded);
            len += encoded.len();
        }
        out.len = len as u8;
        out
    }

    pub fn as_str(&self) -> &str {
        std::str::from_utf8(&self.bytes[..self.len as usize]).unwrap_or("")
    }

    pub fn is_none(&self) -> bool {
        self.len == 0
    }
}

impl Default for AnimationName {
    fn default() -> Self {
        AnimationName::NONE
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum TimingFunction {
    #[default]
    Ease,
    Linear,
    EaseIn,
    EaseOut,
    EaseInOut,
    /// Control points in thousandths (`cubic-bezier(x1, y1, x2, y2)`).
    CubicBezier(i32, i32, i32, i32),
    /// Step count and whether the last step holds the end value.
    Steps(i32, bool),
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum AnimationDirection {
    #[default]
    Normal,
    Reverse,
    Alternate,
    AlternateReverse,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum AnimationFill {
    #[default]
    None,
    Forwards,
    Backwards,
    Both,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum AnimationPlayState {
    #[default]
    Running,
    Paused,
}

/// One CSS animation (`animation` shorthand or its longhands). Durations are
/// milliseconds; the iteration count and cubic-bezier coordinates are
/// thousandths so the style stays `Copy + Eq`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct AnimationSpec {
    pub name: AnimationName,
    pub duration_ms: i32,
    pub delay_ms: i32,
    pub timing: TimingFunction,
    /// Iteration count in thousandths; `-1` means `infinite`.
    pub iterations_milli: i32,
    pub direction: AnimationDirection,
    pub fill: AnimationFill,
    pub play_state: AnimationPlayState,
}

impl Default for AnimationSpec {
    fn default() -> Self {
        AnimationSpec {
            name: AnimationName::NONE,
            duration_ms: 0,
            delay_ms: 0,
            timing: TimingFunction::Ease,
            iterations_milli: 1000,
            direction: AnimationDirection::Normal,
            fill: AnimationFill::None,
            play_state: AnimationPlayState::Running,
        }
    }
}

/// Most CSS transitions kept on one element. The dock row wears four (its
/// faces) and the dock backing several colour edges; eight is room for both.
pub const MAX_CSS_TRANSITIONS: usize = 8;

/// The properties the engine can interpolate for a CSS transition. Unsupported
/// names parse as `Other` so a shorthand's slot count stays honest; they snap
/// like a zero-duration transition.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum TransitionProperty {
    #[default]
    All,
    Top,
    Right,
    Bottom,
    Left,
    Transform,
    Opacity,
    Other,
}

/// One CSS transition (`transition` shorthand or its longhands). Times are
/// milliseconds; `duration_ms == 0` means the property changes immediately.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct TransitionSpec {
    pub property: TransitionProperty,
    pub duration_ms: i32,
    pub delay_ms: i32,
    pub timing: TimingFunction,
}

impl Default for TransitionSpec {
    fn default() -> TransitionSpec {
        TransitionSpec {
            property: TransitionProperty::All,
            duration_ms: 0,
            delay_ms: 0,
            timing: TimingFunction::Ease,
        }
    }
}

/// One 2D transform function from a `transform` list. Values are fixed
/// point so `ComputedStyle` stays `Copy + Eq`: translations in thousandths
/// of a pixel, scales in thousandths (1000 = 1), rotations in thousandths
/// of a degree.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum TransformOp {
    Translate { x: i32, y: i32 },
    Scale { x: i32, y: i32 },
    Rotate(i32),
}

/// Most transform functions kept on one element. The Manager's window
/// effects use at most two (`translate(...) scale(...)`).
pub const MAX_TRANSFORM_OPS: usize = 4;

/// A parsed `transform` list, applied left to right around `transform-origin`.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct TransformList {
    ops: [TransformOp; MAX_TRANSFORM_OPS],
    count: u8,
}

impl TransformList {
    pub const IDENTITY: TransformList = TransformList {
        ops: [TransformOp::Translate { x: 0, y: 0 }; MAX_TRANSFORM_OPS],
        count: 0,
    };

    pub fn is_identity(&self) -> bool {
        self.count == 0
    }

    pub fn ops(&self) -> &[TransformOp] {
        &self.ops[..self.count as usize]
    }

    pub fn len(&self) -> usize {
        self.count as usize
    }

    pub fn is_empty(&self) -> bool {
        self.count == 0
    }

    fn push(&mut self, op: TransformOp) {
        if (self.count as usize) < MAX_TRANSFORM_OPS {
            self.ops[self.count as usize] = op;
            self.count += 1;
        }
    }

    pub fn from_ops(ops: &[TransformOp]) -> TransformList {
        let mut list = TransformList::default();
        for op in ops {
            list.push(*op);
        }
        list
    }

    /// True when the list is only translations (no scale or rotation).
    pub fn is_translation_only(&self) -> bool {
        self.ops().iter().all(|op| matches!(op, TransformOp::Translate { .. }))
    }
}

impl Default for TransformList {
    fn default() -> Self {
        TransformList::IDENTITY
    }
}

/// The resolved style for one element.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct ComputedStyle {
    pub display: Display,
    pub color: Color,
    pub background: Option<Color>,
    /// Outer `box-shadow` painted behind the border box (not inherited).
    pub box_shadow: Option<BoxShadow>,
    /// `background-image: linear-gradient(...)` painted over the background.
    pub background_image: Option<LinearGradient>,
    /// `background-image: url(...)` source (data URLs are decoded at layout).
    pub background_url: ContentString,
    /// `background-repeat` tiles the background image horizontally (default true).
    pub background_repeat_x: bool,
    /// `background-repeat` tiles the background image vertically (default true).
    pub background_repeat_y: bool,
    /// `background-size` for the background image (default auto = intrinsic).
    pub background_size: BackgroundSize,
    /// `background-position` x and y lengths/percentages (default 0% 0%).
    pub background_position: (Length, Length),
    /// Text scale for `jawn-ui`'s 7px bitmap font (font-size / 7, at least 1).
    pub font_scale: i32,
    /// The root element's font scale, for `rem` lengths.
    pub root_font_scale: i32,
    pub text_align: TextAlign,
    /// `direction`: base paragraph direction for bidi layout (inherited).
    pub direction: Direction,
    /// `unicode-bidi`: bidi embedding/override mode for this box (not inherited).
    pub unicode_bidi: UnicodeBidi,
    /// Custom properties (`--name: value`) inherited to descendants.
    pub custom: CustomProperties,
    /// `content` text generated for a `::before`/`::after` pseudo-element.
    pub content: ContentString,
    /// `text-transform` applied when text is collected for layout (inherited).
    pub text_transform: TextTransform,
    /// Font family selected from the CSS `font-family` (inherited).
    pub font_family: FontFamily,
    /// The full inherited CSS `font-family` list (`Georgia, serif`), used by
    /// the real font stack to choose the installed face. Fixed-size so
    /// `ComputedStyle` stays `Copy`; empty means the initial face.
    pub font_family_css: ContentString,
    /// Font weight 100..900 (inherited).
    pub font_weight: i32,
    /// Font style (inherited).
    pub font_style: FontStyle,
    /// Extra pixels between characters (inherited).
    pub letter_spacing: i32,
    /// Extra pixels around spaces (inherited).
    pub word_spacing: i32,
    /// Inherited `text-shadow` painted behind the glyphs.
    pub text_shadow: Option<TextShadow>,
    /// Decoration lines painted with collected text (inherited).
    pub text_decoration: TextDecoration,
    /// Whether text wraps at the containing block width (inherited).
    pub white_space: WhiteSpace,
    /// Overflowing inline text: clip or end with an ellipsis.
    pub text_overflow: TextOverflow,
    /// Word breaking (`word-break`/`overflow-wrap`), inherited.
    pub word_break: WordBreak,
    /// `visibility: hidden` keeps layout space but skips painting (inherited).
    pub visibility: Visibility,
    /// `pointer-events: none` skips hit testing unless a descendant re-enables it (inherited).
    pub pointer_events: bool,
    /// CSS `cursor` shape (inherited); the host shows it for the element under the pointer.
    pub cursor: Cursor,
    /// Line box height override (inherited).
    pub line_height: LineHeight,
    /// List item marker style (inherited).
    pub list_style: ListStyle,
    /// Box opacity in hundredths (100 = opaque); applies to the whole subtree.
    pub opacity: i32,
    /// First-line indent in pixels (inherited).
    pub text_indent: i32,
    /// Inline-level vertical alignment (inline-block boxes).
    pub vertical_align: VerticalAlign,
    pub margin: Edges,
    /// Percentage halves of the `margin` sides, resolved against the containing
    /// block's content width; `0` means the side names no percentage.
    pub margin_percent: Edges,
    pub padding: Edges,
    /// Percentage halves of the `padding` sides, like `margin_percent`.
    pub padding_percent: Edges,
    /// Border widths on the four sides, inside margin, outside padding.
    pub border: Edges,
    /// Border colour; `None` paints the text `color` (CSS currentcolor).
    pub border_color: Option<Color>,
    /// Per-side border colours (`top`, `right`, `bottom`, `left`).
    pub border_colors: [Option<Color>; 4],
    /// Corner radii in pixels: `[top-left, top-right, bottom-right, bottom-left]`.
    pub border_radius: [i32; 4],
    /// Per-corner `border-radius` percentage (e.g. `50` for `50%`); `-1` when the
    /// corner was given as a pixel length. Resolved against the border box at paint.
    pub border_radius_pct: [i32; 4],
    /// Border line style (`solid` by default).
    pub border_style: BorderStyle,
    /// Per-side border styles (`top`, `right`, `bottom`, `left`).
    pub border_styles: [Option<BorderStyle>; 4],
    /// `outline` thickness (medium 2px until the shorthand or width sets one).
    pub outline_width: i32,
    /// Outline colour; `None` uses `color`.
    pub outline_color: Option<Color>,
    /// Outline line style; `None` paints nothing.
    pub outline_style: BorderStyle,
    /// Gap between the border edge and the outline (may be negative).
    pub outline_offset: i32,
    /// `margin-left: auto`: centre a block with a declared width.
    pub margin_left_auto: bool,
    /// `margin-right: auto`: centre a block with a declared width.
    pub margin_right_auto: bool,
    /// Optional explicit content width (pixels or a percentage).
    pub width: Option<Length>,
    /// Optional minimum content width (pixels or a percentage).
    pub min_width: Option<Length>,
    /// Optional maximum content width (pixels or a percentage).
    pub max_width: Option<Length>,
    /// Optional explicit content height in pixels.
    pub height: Option<i32>,
    /// `height: N%`, resolved against the containing block's definite height
    /// in layout (the Guide companion's `height: 100%` canvas host).
    pub height_percent: Option<i32>,
    /// A `calc()` height that mixes px and a percentage of the containing
    /// block height (`height: calc(100% - 34px)`).
    pub height_calc: Option<Length>,
    /// `width`/`height` counting only content (`content-box` default) or the
    /// full padding+border box (`border-box`).
    pub box_sizing: BoxSizing,
    /// Minimum and maximum content heights in pixels.
    pub min_height: Option<i32>,
    pub max_height: Option<i32>,
    /// `overflow-x`: hidden/scroll/auto clips child content horizontally.
    pub overflow_x: Overflow,
    /// `overflow-y`: hidden/scroll/auto clips child content vertically.
    pub overflow_y: Overflow,
    /// `scrollbar-width: none` suppresses the engine's painted scrollbar.
    /// The WebUI sets it on every element; `false` keeps the engine bar.
    pub scrollbar_hidden: bool,
    pub flex_direction: FlexDirection,
    /// Whether a row flex container breaks its items onto multiple lines.
    pub flex_wrap: FlexWrap,
    pub justify_content: JustifyContent,
    pub align_items: AlignItems,
    /// Per-item cross-axis alignment (`align-self`); `None` is `auto`.
    pub align_self: Option<AlignItems>,
    /// Grid container default horizontal alignment of items in their cell.
    pub justify_items: JustifyItems,
    /// Per-item horizontal alignment (`justify-self`); `None` is `auto`.
    pub justify_self: Option<JustifyItems>,
    /// Flex/grid item order (`order`), ascending.
    pub order: i32,
    /// Row gap between flex lines and column gap between items, in pixels.
    pub row_gap: i32,
    pub column_gap: i32,
    /// Flex grow/shrink factors stored in hundredths (100 = 1.0) so the
    /// style stays `Eq`; default shrink is 1.0 (100), default grow 0.
    pub flex_grow: i32,
    pub flex_shrink: i32,
    /// Preferred main size before free space is distributed; `None` is auto.
    pub flex_basis: Option<Length>,
    /// Take the box out of flow and float it to the left or right edge.
    pub float: FloatSide,
    /// Move the box below floats on the named side(s).
    pub clear: Clear,
    /// Positioning scheme (`static` by default).
    pub position: Position,
    /// `transform: translate(dx, dy)` offset in pixels (not inherited).
    pub transform_translate: Option<(i32, i32)>,
    /// Full `transform` list (translate/scale/rotate); not inherited.
    pub transform: TransformList,
    /// `transform-origin` x/y; not inherited, default 50% 50%.
    pub transform_origin: (Length, Length),
    /// `z-index` (0 for `auto`; not inherited).
    pub z_index: i32,
    /// `align-content` for multi-line flex/grid containers.
    pub align_content: JustifyContent,
    /// `grid-auto-flow` placement direction/dense.
    pub grid_auto_flow: GridAutoFlow,
    /// Inset offsets for relative/absolute/fixed positioning (px or percent).
    pub top: Option<Length>,
    pub right: Option<Length>,
    pub bottom: Option<Length>,
    pub left: Option<Length>,
    /// Explicit grid column tracks (`grid-template-columns`); empty means one
    /// implicit auto column.
    pub grid_columns: GridTemplate,
    /// Explicit grid row tracks (`grid-template-rows`); missing rows are auto.
    pub grid_rows: GridTemplate,
    /// Explicit item placement (`grid-column`/`grid-row` and their longhands).
    pub grid_item: GridItemPlacement,
    /// `grid-template-areas` named cells.
    pub grid_areas: GridAreas,
    /// `grid-area: <name>`: the area-name hash for this item (0 = none).
    pub grid_area: u32,
    /// Preferred `aspect-ratio` as `(width, height)`; derives an auto height.
    pub aspect_ratio: Option<(i32, i32)>,
    /// Attribute width/height aspect size of a replaced element; cleared when
    /// CSS `height` or `aspect-ratio` overrides it.
    pub replaced_intrinsic_size: Option<(i32, i32)>,
    /// `object-fit` and `object-position` for replaced elements.
    pub object_fit: ObjectFit,
    pub object_position: (Length, Length),
    /// `background-clip`: which box the background colour fills.
    pub background_clip: BackgroundClip,
    /// `tab-size` for `\t` expansion (inherited).
    pub tab_size: TabSize,
    /// `hyphens`: soft-hyphen break points (inherited).
    pub hyphens: Hyphens,
    /// CSS animations from `animation`/longhands (not inherited).
    pub animations: [AnimationSpec; MAX_CSS_ANIMATIONS],
    /// How many entries of `animations` are active.
    pub animation_count: u8,
    /// CSS transitions from `transition`/longhands (not inherited).
    pub transitions: [TransitionSpec; MAX_CSS_TRANSITIONS],
    /// How many entries of `transitions` are active.
    pub transition_count: u8,
}

impl Default for ComputedStyle {
    fn default() -> Self {
        ComputedStyle::initial()
    }
}

impl ComputedStyle {
    pub fn initial() -> ComputedStyle {
        ComputedStyle {
            display: Display::Inline,
            color: Color::BLACK,
            background: None,
            box_shadow: None,
            background_image: None,
            background_url: ContentString::EMPTY,
            background_repeat_x: true,
            background_repeat_y: true,
            background_size: BackgroundSize::Auto,
            background_position: (Length::Percent(0), Length::Percent(0)),
            font_scale: 1,
            root_font_scale: 1,
            direction: Direction::Ltr,
            unicode_bidi: UnicodeBidi::Normal,
            custom: CustomProperties::new(),
            content: ContentString::EMPTY,
            text_align: TextAlign::Left,
            text_transform: TextTransform::None,
            font_family: FontFamily::Mono,
            font_family_css: ContentString::EMPTY,
            font_weight: 400,
            font_style: FontStyle::Normal,
            letter_spacing: 0,
            word_spacing: 0,
            text_shadow: None,
            text_decoration: TextDecoration::default(),
            white_space: WhiteSpace::Normal,
            text_overflow: TextOverflow::Clip,
            word_break: WordBreak::Normal,
            visibility: Visibility::Visible,
            pointer_events: true,
            cursor: Cursor::Auto,
            line_height: LineHeight::Normal,
            list_style: ListStyle::Disc,
            opacity: 100,
            text_indent: 0,
            vertical_align: VerticalAlign::Baseline,
            margin: Edges::default(),
            margin_percent: Edges::default(),
            padding: Edges::default(),
            padding_percent: Edges::default(),
            border: Edges::default(),
            border_color: None,
            border_colors: [None; 4],
            border_radius: [0; 4],
            border_radius_pct: [-1; 4],
            border_style: BorderStyle::Solid,
            border_styles: [None; 4],
            outline_width: 2,
            outline_color: None,
            outline_style: BorderStyle::None,
            outline_offset: 0,
            margin_left_auto: false,
            margin_right_auto: false,
            width: None,
            min_width: None,
            max_width: None,
            height: None,
            height_percent: None,
            height_calc: None,
            box_sizing: BoxSizing::ContentBox,
            min_height: None,
            max_height: None,
            overflow_x: Overflow::Visible,
            overflow_y: Overflow::Visible,
            scrollbar_hidden: false,
            flex_direction: FlexDirection::Row,
            flex_wrap: FlexWrap::NoWrap,
            justify_content: JustifyContent::FlexStart,
            align_items: AlignItems::Stretch,
            align_self: None,
            order: 0,
            row_gap: 0,
            column_gap: 0,
            flex_grow: 0,
            flex_shrink: 100,
            flex_basis: None,
            float: FloatSide::None,
            clear: Clear::None,
            grid_columns: GridTemplate::default(),
            grid_rows: GridTemplate::default(),
            grid_item: GridItemPlacement::default(),
            grid_areas: GridAreas::default(),
            grid_area: 0,
            aspect_ratio: None,
            replaced_intrinsic_size: None,
            object_fit: ObjectFit::Fill,
            object_position: (Length::Percent(50), Length::Percent(50)),
            background_clip: BackgroundClip::BorderBox,
            tab_size: TabSize::Spaces(8),
            hyphens: Hyphens::Manual,
            justify_items: JustifyItems::Stretch,
            justify_self: None,
            position: Position::Static,
            transform_translate: None,
            transform: TransformList::IDENTITY,
            transform_origin: (Length::Percent(50), Length::Percent(50)),
            z_index: 0,
            align_content: JustifyContent::FlexStart,
            grid_auto_flow: GridAutoFlow::Row,
            top: None,
            right: None,
            bottom: None,
            left: None,
            animations: [AnimationSpec::default(); MAX_CSS_ANIMATIONS],
            animation_count: 0,
            transitions: [TransitionSpec::default(); MAX_CSS_TRANSITIONS],
            transition_count: 0,
        }
    }

    /// UA defaults for one element, inheriting color, font scale and alignment.
    pub fn for_tag(tag: &str, inherited: &ComputedStyle) -> ComputedStyle {
        let mut style = ComputedStyle {
            display: default_display(tag),
            color: inherited.color,
            background: None,
            box_shadow: None,
            background_image: None,
            background_url: ContentString::EMPTY,
            background_repeat_x: true,
            background_repeat_y: true,
            background_size: BackgroundSize::Auto,
            background_position: (Length::Percent(0), Length::Percent(0)),
            font_scale: inherited.font_scale,
            root_font_scale: inherited.root_font_scale,
            direction: inherited.direction,
            unicode_bidi: UnicodeBidi::Normal,
            custom: inherited.custom,
            content: ContentString::EMPTY,
            text_align: inherited.text_align,
            text_transform: inherited.text_transform,
            font_family: inherited.font_family,
            font_family_css: inherited.font_family_css,
            font_weight: inherited.font_weight,
            font_style: inherited.font_style,
            letter_spacing: inherited.letter_spacing,
            word_spacing: inherited.word_spacing,
            text_shadow: inherited.text_shadow,
            text_decoration: inherited.text_decoration,
            white_space: inherited.white_space,
            text_overflow: TextOverflow::Clip,
            word_break: inherited.word_break,
            visibility: inherited.visibility,
            pointer_events: inherited.pointer_events,
            cursor: inherited.cursor,
            line_height: inherited.line_height,
            list_style: inherited.list_style,
            opacity: 100,
            text_indent: inherited.text_indent,
            vertical_align: VerticalAlign::Baseline,
            margin: Edges::default(),
            margin_percent: Edges::default(),
            padding: Edges::default(),
            padding_percent: Edges::default(),
            border: Edges::default(),
            border_color: None,
            border_colors: [None; 4],
            border_radius: [0; 4],
            border_radius_pct: [-1; 4],
            border_style: BorderStyle::Solid,
            border_styles: [None; 4],
            outline_width: 2,
            outline_color: None,
            outline_style: BorderStyle::None,
            outline_offset: 0,
            margin_left_auto: false,
            margin_right_auto: false,
            width: None,
            min_width: None,
            max_width: None,
            height: None,
            height_percent: None,
            height_calc: None,
            box_sizing: BoxSizing::ContentBox,
            min_height: None,
            max_height: None,
            overflow_x: Overflow::Visible,
            overflow_y: Overflow::Visible,
            scrollbar_hidden: false,
            flex_direction: FlexDirection::Row,
            flex_wrap: FlexWrap::NoWrap,
            justify_content: JustifyContent::FlexStart,
            align_items: AlignItems::Stretch,
            align_self: None,
            order: 0,
            row_gap: 0,
            column_gap: 0,
            flex_grow: 0,
            flex_shrink: 100,
            flex_basis: None,
            float: FloatSide::None,
            clear: Clear::None,
            grid_columns: GridTemplate::default(),
            grid_rows: GridTemplate::default(),
            grid_item: GridItemPlacement::default(),
            grid_areas: GridAreas::default(),
            grid_area: 0,
            aspect_ratio: None,
            replaced_intrinsic_size: None,
            object_fit: ObjectFit::Fill,
            object_position: (Length::Percent(50), Length::Percent(50)),
            background_clip: BackgroundClip::BorderBox,
            tab_size: inherited.tab_size,
            hyphens: inherited.hyphens,
            justify_items: JustifyItems::Stretch,
            justify_self: None,
            position: Position::Static,
            transform_translate: None,
            transform: TransformList::IDENTITY,
            transform_origin: (Length::Percent(50), Length::Percent(50)),
            z_index: 0,
            align_content: JustifyContent::FlexStart,
            grid_auto_flow: GridAutoFlow::Row,
            top: None,
            right: None,
            bottom: None,
            left: None,
            animations: [AnimationSpec::default(); MAX_CSS_ANIMATIONS],
            animation_count: 0,
            transitions: [TransitionSpec::default(); MAX_CSS_TRANSITIONS],
            transition_count: 0,
        };
        apply_ua_typography(tag, &mut style);
        style
    }
}

/// UA defaults for common typography tags: heading sizes and margins, the
/// horizontal rule, list indentation and blockquote margins. Stylesheet rules
/// and inline styles override these because they apply after.
fn apply_ua_typography(tag: &str, style: &mut ComputedStyle) {
    match tag {
        "h1" | "h2" => {
            style.font_scale = style.font_scale.max(2);
            style.margin.top = 7;
            style.margin.bottom = 7;
        }
        "h3" => {
            style.margin.top = 4;
            style.margin.bottom = 4;
        }
        "h4" | "h5" | "h6" => {
            style.margin.top = 3;
            style.margin.bottom = 3;
        }
        "hr" => {
            style.margin.top = 4;
            style.margin.bottom = 4;
            style.border.top = 1;
        }
        "ul" => {
            style.padding.left = 14;
            style.list_style = ListStyle::Disc;
        }
        "ol" => {
            style.padding.left = 14;
            style.list_style = ListStyle::Decimal;
        }
        "td" | "th" => {
            style.flex_grow = 100;
            style.flex_shrink = 100;
        }
        "blockquote" => {
            style.margin.top = 7;
            style.margin.bottom = 7;
            style.margin.left = 14;
            style.margin.right = 14;
        }
        _ => {}
    }
}

/// Resolve the cascade for one element: UA defaults, matching sheet rules by
/// specificity/source order, then the inline `style` attribute.
/// A4.4 house display cap: the minimum `font_scale` the house user stylesheet
/// enforces for untrusted pages (14 px for the 7 px bitmap font).
pub const HOUSE_MIN_FONT_SCALE: i32 = 2;

/// A4.4 house CSS/display caps applied after the cascade when the house user
/// stylesheet is installed (`!sheet.user_rules.is_empty()`): no pinned
/// `position: fixed` overlays and 1 px tracking pixels hidden.
fn apply_house_caps(element: &Element, style: &mut ComputedStyle) {
    if style.font_scale < HOUSE_MIN_FONT_SCALE {
        style.font_scale = HOUSE_MIN_FONT_SCALE;
        if style.root_font_scale < HOUSE_MIN_FONT_SCALE {
            style.root_font_scale = HOUSE_MIN_FONT_SCALE;
        }
    }
    if style.position == Position::Fixed {
        style.position = Position::Static;
    }
    if matches!(
        element.tag.as_str(),
        "img" | "iframe" | "embed" | "object" | "video"
    ) {
        let wide_one = matches!(style.width, Some(Length::Px(1)));
        let tall_one = style.height == Some(1);
        if wide_one || tall_one {
            style.display = Display::None;
        }
    }
}

pub fn compute_style(
    element: &Element,
    ancestors: &[&Element],
    parent: &ComputedStyle,
    sheet: &StyleSheet,
) -> ComputedStyle {
    compute_style_for(element, ancestors, parent, sheet, None)
}

/// Resolve the style for one element or one of its `::before`/`::after`
/// pseudo-elements.
pub fn compute_pseudo_style(
    element: &Element,
    ancestors: &[&Element],
    parent: &ComputedStyle,
    sheet: &StyleSheet,
    pseudo: PseudoElement,
) -> ComputedStyle {
    compute_style_for(element, ancestors, parent, sheet, Some(pseudo))
}

fn compute_style_for(
    element: &Element,
    ancestors: &[&Element],
    parent: &ComputedStyle,
    sheet: &StyleSheet,
    pseudo: Option<PseudoElement>,
) -> ComputedStyle {
    let mut style = ComputedStyle::for_tag(&element.tag, parent);
    apply_form_control_ua(element, &mut style);
    apply_replaced_ua(element, &mut style);
    // The HTML `hidden` attribute maps to the UA sheet's `[hidden] { display:
    // none }` (the Guide companion's bubble, suggestions and menus carry it).
    // Applied before author rules so an explicit stylesheet `display` still
    // wins, matching a browser.
    if pseudo.is_none() && element.attr("hidden").is_some() {
        style.display = Display::None;
    }
    let mut matched: Vec<(u32, usize, &Declaration)> = Vec::new();
    for order in sheet.candidate_rule_indices(element.id(), element.attr("class"), &element.tag) {
        let rule = &sheet.rules[order];
        if rule.media.is_some() {
            continue;
        }
        let mut specificity: Option<u32> = None;
        for selector in &rule.selectors {
            let matches = match pseudo {
                Some(pseudo) => selector.matches_tree_pseudo(element, ancestors, pseudo),
                None => selector.matches_tree(element, ancestors),
            };
            if matches {
                let value = selector.specificity();
                specificity = Some(specificity.map_or(value, |current| current.max(value)));
            }
        }
        if let Some(specificity) = specificity {
            for declaration in &rule.declarations {
                matched.push((specificity, order, declaration));
            }
        }
    }
    matched.sort_by_key(|(specificity, order, _)| (*specificity, *order));
    let inline: Vec<Declaration> = element
        .attr("style")
        .map(parse_declarations)
        .unwrap_or_default();
    // Author normal declarations first, then inline normal; `!important`
    // declarations outrank every normal one, with inline `!important` last;
    // house user-origin rules apply last.
    let mut ordered: Vec<&Declaration> = Vec::new();
    for (_, _, declaration) in matched.iter().filter(|(_, _, d)| !d.important) {
        ordered.push(declaration);
    }
    for declaration in inline.iter().filter(|d| !d.important) {
        ordered.push(declaration);
    }
    for (_, _, declaration) in matched.iter().filter(|(_, _, d)| d.important) {
        ordered.push(declaration);
    }
    for declaration in inline.iter().filter(|d| d.important) {
        ordered.push(declaration);
    }
    for rule in &sheet.user_rules {
        if rule.media.is_some() {
            continue;
        }
        let matches = rule.selectors.iter().any(|selector| match pseudo {
            Some(pseudo) => selector.matches_tree_pseudo(element, ancestors, pseudo),
            None => selector.matches_tree(element, ancestors),
        });
        if matches {
            for declaration in &rule.declarations {
                ordered.push(declaration);
            }
        }
    }
    for declaration in &ordered {
        if let Some(name) = declaration.property.strip_prefix("--") {
            if !name.is_empty() {
                style.custom.set(&declaration.property, declaration.value.trim());
            }
        }
    }
    // Resolve `font-size` first so `em`/`rem` lengths elsewhere see the
    // element's final font scale.
    for declaration in &ordered {
        if declaration.property.starts_with("--") {
            continue;
        }
        if declaration.property.eq_ignore_ascii_case("font-size") {
            let value = resolve_custom_properties(&declaration.value, &style.custom);
            apply_property(&mut style, &declaration.property, value.trim(), parent.font_scale);
        }
    }
    if ancestors.is_empty() {
        style.root_font_scale = style.font_scale;
    }
    for declaration in &ordered {
        if declaration.property.starts_with("--") {
            continue;
        }
        let resolved = resolve_custom_properties(&declaration.value, &style.custom);
        let value = resolved.trim();
        if declaration.property.eq_ignore_ascii_case("cursor") {
            let lower = value.to_ascii_lowercase();
            if lower == "inherit" || lower == "unset" {
                style.cursor = parent.cursor;
                continue;
            }
            if lower == "initial" {
                style.cursor = Cursor::Auto;
                continue;
            }
        }
        apply_property(&mut style, &declaration.property, value, parent.font_scale);
    }
    if !sheet.user_rules.is_empty() && style.font_scale < HOUSE_MIN_FONT_SCALE {
        style.font_scale = HOUSE_MIN_FONT_SCALE;
        if ancestors.is_empty() {
            style.root_font_scale = style.font_scale;
        }
    }
    let font_scale = style.font_scale;
    let root_scale = style.root_font_scale;
    style.width = style.width.map(|length| finalize_length(length, font_scale, root_scale));
    style.min_width = style.min_width.map(|length| finalize_length(length, font_scale, root_scale));
    style.max_width = style.max_width.map(|length| finalize_length(length, font_scale, root_scale));
    style.flex_basis = style.flex_basis.map(|length| finalize_length(length, font_scale, root_scale));
    style.top = style.top.map(|length| finalize_length(length, font_scale, root_scale));
    style.right = style.right.map(|length| finalize_length(length, font_scale, root_scale));
    style.bottom = style.bottom.map(|length| finalize_length(length, font_scale, root_scale));
    style.left = style.left.map(|length| finalize_length(length, font_scale, root_scale));
    if !sheet.user_rules.is_empty() {
        apply_house_caps(element, &mut style);
    }
    style
}

fn apply_replaced_ua(element: &Element, style: &mut ComputedStyle) {
    let (default_width, default_height) = match element.tag.as_str() {
        "img" => (16, 16),
        "canvas" | "video" | "iframe" | "embed" | "object" | "svg" => (300, 150),
        _ => return,
    };
    style.display = Display::InlineBlock;
    if style.width.is_none() {
        style.width = Some(Length::Px(
            attr_dimension(element, "width").unwrap_or(default_width),
        ));
    }
    if style.height.is_none() {
        style.height = Some(attr_dimension(element, "height").unwrap_or(default_height));
    }
    if style.background.is_none()
        && element.tag != "canvas"
        && element.tag != "img"
        && element.tag != "svg"
    {
        // A transparent canvas, img or inline svg shows what is behind it; the
        // grey box was a placeholder that showed around transparent pixels
        // (the companion face, job 00000458; icon-set images, job 00000475).
        style.background = Some(Color::rgba(224, 224, 224, 255));
    }
    if let (Some(width), Some(height)) = (
        attr_dimension(element, "width"),
        attr_dimension(element, "height"),
    ) {
        style.replaced_intrinsic_size = Some((width, height));
    }
}

/// A presentational `width`/`height` attribute as a positive pixel length.
fn attr_dimension(element: &Element, name: &str) -> Option<i32> {
    let value = element.attr(name)?.trim();
    let digits = value.strip_suffix("px").unwrap_or(value).trim();
    let number: i32 = digits.parse().ok()?;
    if number > 0 {
        Some(number)
    } else {
        None
    }
}

fn apply_form_control_ua(element: &Element, style: &mut ComputedStyle) {
    let border = Edges {
        top: 1,
        right: 1,
        bottom: 1,
        left: 1,
    };
    match element.tag.as_str() {
        "input" => {
            let kind = element
                .attr("type")
                .unwrap_or("text")
                .to_ascii_lowercase();
            if kind == "hidden" {
                style.display = Display::None;
                return;
            }
            style.display = Display::InlineBlock;
            style.border = border;
            style.border_color = Some(Color::rgba(90, 90, 90, 255));
            style.color = Color::BLACK;
            if kind == "checkbox" || kind == "radio" {
                style.background = Some(Color::WHITE);
                style.width = Some(Length::Px(10));
                style.height = Some(10);
            } else if matches!(kind.as_str(), "submit" | "reset" | "button" | "image") {
                style.background = Some(Color::rgba(220, 220, 220, 255));
                style.padding = Edges {
                    top: 2,
                    right: 2,
                    bottom: 2,
                    left: 2,
                };
            } else if kind == "range" {
                style.background = Some(Color::rgba(230, 230, 230, 255));
                style.padding = Edges::default();
                style.width = Some(Length::Px(120));
                style.height = Some(12);
            } else if kind == "color" {
                style.padding = Edges {
                    top: 1,
                    right: 1,
                    bottom: 1,
                    left: 1,
                };
                style.width = Some(Length::Px(24));
                style.height = Some(24);
            } else {
                style.background = Some(Color::WHITE);
                style.padding = Edges {
                    top: 2,
                    right: 2,
                    bottom: 2,
                    left: 2,
                };
                style.width = Some(Length::Px(if kind == "file" { 180 } else { 100 }));
            }
        }
        "textarea" => {
            style.display = Display::InlineBlock;
            style.background = Some(Color::WHITE);
            style.border = border;
            style.border_color = Some(Color::rgba(90, 90, 90, 255));
            style.color = Color::BLACK;
            style.white_space = WhiteSpace::PreWrap;
            style.padding = Edges {
                top: 2,
                right: 2,
                bottom: 2,
                left: 2,
            };
            style.width = Some(Length::Px(150));
            style.height = Some(30);
        }
        "progress" | "meter" => {
            style.display = Display::InlineBlock;
            style.background = Some(Color::rgba(230, 230, 230, 255));
            style.border = border;
            style.border_color = Some(Color::rgba(90, 90, 90, 255));
            style.color = Color::BLACK;
            style.padding = Edges::default();
            style.width = Some(Length::Px(120));
            style.height = Some(10);
        }
        "select" => {
            style.display = Display::InlineBlock;
            style.background = Some(Color::WHITE);
            style.border = border;
            style.border_color = Some(Color::rgba(90, 90, 90, 255));
            style.color = Color::BLACK;
            style.padding = Edges {
                top: 2,
                right: 2,
                bottom: 2,
                left: 2,
            };
        }
        "button" => {
            style.display = Display::InlineBlock;
            style.background = Some(Color::rgba(220, 220, 220, 255));
            style.border = border;
            style.border_color = Some(Color::rgba(90, 90, 90, 255));
            style.color = Color::BLACK;
            style.padding = Edges {
                top: 2,
                right: 2,
                bottom: 2,
                left: 2,
            };
        }
        _ => {}
    }
    // A focused form control shows the UA focus ring (2px blue outline) unless
    // the page cascade overrides it; the snapshot marks the live active element.
    if matches!(element.tag.as_str(), "input" | "textarea" | "select" | "button")
        && element.attr("data-jawnos-live-focus").is_some()
    {
        style.outline_style = BorderStyle::Solid;
        style.outline_width = 2;
        style.outline_color = Some(Color::rgba(26, 115, 232, 255));
    }
}

fn parse_inset_shorthand(value: &str) -> Option<[Option<Length>; 4]> {
    fn parse_side(token: &str) -> Option<Option<Length>> {
        if token.eq_ignore_ascii_case("auto") {
            Some(None)
        } else {
            parse_offset_length(token).map(Some)
        }
    }

    // Split at top level so `calc(100% - 10px)` stays one token instead of
    // being shredded by split_whitespace into unparseable fragments.
    let owned: Vec<String> = split_css_top_level(value, &[' ', '\t', '\n', '\r'])
        .into_iter()
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
        .collect();
    let tokens: Vec<&str> = owned.iter().map(String::as_str).collect();
    Some(match tokens.len() {
        1 => {
            let side = parse_side(tokens[0])?;
            [side, side, side, side]
        }
        2 => {
            let vertical = parse_side(tokens[0])?;
            let horizontal = parse_side(tokens[1])?;
            [vertical, horizontal, vertical, horizontal]
        }
        3 => {
            let top = parse_side(tokens[0])?;
            let horizontal = parse_side(tokens[1])?;
            let bottom = parse_side(tokens[2])?;
            [top, horizontal, bottom, horizontal]
        }
        4 => {
            let mut sides = [None; 4];
            for index in 0..4 {
                sides[index] = parse_side(tokens[index])?;
            }
            sides
        }
        _ => return None,
    })
}

fn apply_inset_shorthand(style: &mut ComputedStyle, value: &str) {
    if let Some(sides) = parse_inset_shorthand(value) {
        style.top = sides[0];
        style.right = sides[1];
        style.bottom = sides[2];
        style.left = sides[3];
    }
}

/// Parse a CSS `cursor` value: a comma-separated list of `url()` images with
/// optional hotspots ending in one keyword. The keyword wins; the image URLs
/// are not fetched yet, so `url('/cursors/pointer.png') 12 7, pointer` resolves
/// to `pointer` and a list with no keyword keeps the inherited cursor.
fn parse_cursor_value(value: &str) -> Option<Cursor> {
    for part in value.split(',') {
        let trimmed = part.trim();
        if trimmed.is_empty() || trimmed.to_ascii_lowercase().starts_with("url(") {
            continue;
        }
        let mut found = None;
        for token in trimmed.split_whitespace() {
            if let Some(cursor) = Cursor::from_keyword(token) {
                found = Some(cursor);
            }
        }
        if found.is_some() {
            return found;
        }
    }
    None
}

fn apply_property(style: &mut ComputedStyle, property: &str, value: &str, parent_font_scale: i32) {
    match property {
        "display" => match value.to_ascii_lowercase().as_str() {
            "block" | "flow-root" | "table" | "inline-table" | "table-cell"
            | "table-caption" => style.display = Display::Block,
            "inline" => style.display = Display::Inline,
            "inline-block" => style.display = Display::InlineBlock,
            "none" => style.display = Display::None,
            "flex" | "inline-flex" | "table-row" => style.display = Display::Flex,
            "grid" | "inline-grid" => style.display = Display::Grid,
            "contents" => style.display = Display::Contents,
            _ => {}
        },
        "position" => match value.to_ascii_lowercase().as_str() {
            "static" => style.position = Position::Static,
            "relative" => style.position = Position::Relative,
            "absolute" => style.position = Position::Absolute,
            "fixed" => style.position = Position::Fixed,
            "sticky" => style.position = Position::Sticky,
            _ => {}
        },
        "transform" => {
            style.transform_translate = parse_transform_translate(value);
            style.transform = parse_transform_list(value);
        }
        "transform-origin" => {
            style.transform_origin = parse_transform_origin(value);
        }
        "animation" => {
            let value = value.trim();
            if value.eq_ignore_ascii_case("none") || value.is_empty() {
                style.animation_count = 0;
            } else {
                let specs = parse_animation_list(value);
                let count = specs.len().min(MAX_CSS_ANIMATIONS);
                for (index, spec) in specs.into_iter().take(MAX_CSS_ANIMATIONS).enumerate() {
                    style.animations[index] = spec;
                }
                style.animation_count = count as u8;
            }
        }
        "animation-name" | "animation-duration" | "animation-timing-function"
        | "animation-delay" | "animation-iteration-count" | "animation-direction"
        | "animation-fill-mode" | "animation-play-state" => {
            apply_animation_longhand(style, property, value);
        }
        "transition" => {
            let value = value.trim();
            if value.eq_ignore_ascii_case("none") || value.is_empty() {
                style.transition_count = 0;
            } else {
                let specs = parse_transition_list(value);
                let count = specs.len().min(MAX_CSS_TRANSITIONS);
                for (index, spec) in specs.into_iter().take(MAX_CSS_TRANSITIONS).enumerate() {
                    style.transitions[index] = spec;
                }
                style.transition_count = count as u8;
            }
        }
        "transition-property" | "transition-duration" | "transition-timing-function"
        | "transition-delay" => {
            apply_transition_longhand(style, property, value);
        }
        "z-index" => {
            let lower = value.to_ascii_lowercase();
            if lower == "auto" {
                style.z_index = 0;
            } else if let Ok(index) = value.parse::<i64>() {
                // Manager windows stack at z-index 40000+; clamping to
                // +-1000 ties them all in layout stacking order (job 00000491).
                style.z_index = index.clamp(i32::MIN as i64, i32::MAX as i64) as i32;
            }
        }
        "align-content" => match value.to_ascii_lowercase().as_str() {
            "flex-start" | "start" | "stretch" => style.align_content = JustifyContent::FlexStart,
            "flex-end" | "end" => style.align_content = JustifyContent::FlexEnd,
            "center" => style.align_content = JustifyContent::Center,
            "space-between" => style.align_content = JustifyContent::SpaceBetween,
            "space-around" => style.align_content = JustifyContent::SpaceAround,
            "space-evenly" => style.align_content = JustifyContent::SpaceEvenly,
            _ => {}
        },
        "top" => {
            // `auto` is a real value: it clears a cascaded offset instead of
            // leaving the previous declaration in place (job 00000491).
            if value.trim().eq_ignore_ascii_case("auto") {
                style.top = None;
            } else if let Some(length) = parse_offset_length(value) {
                style.top = Some(length);
            }
        }
        "right" => {
            if value.trim().eq_ignore_ascii_case("auto") {
                style.right = None;
            } else if let Some(length) = parse_offset_length(value) {
                style.right = Some(length);
            }
        }
        "bottom" => {
            if value.trim().eq_ignore_ascii_case("auto") {
                style.bottom = None;
            } else if let Some(length) = parse_offset_length(value) {
                style.bottom = Some(length);
            }
        }
        "left" => {
            if value.trim().eq_ignore_ascii_case("auto") {
                style.left = None;
            } else if let Some(length) = parse_offset_length(value) {
                style.left = Some(length);
            }
        }
        "inset" => apply_inset_shorthand(style, value),
        "float" => match value.to_ascii_lowercase().as_str() {
            "left" | "inline-start" => style.float = FloatSide::Left,
            "right" | "inline-end" => style.float = FloatSide::Right,
            "none" => style.float = FloatSide::None,
            _ => {}
        },
        "clear" => match value.to_ascii_lowercase().as_str() {
            "left" => style.clear = Clear::Left,
            "right" => style.clear = Clear::Right,
            "both" => style.clear = Clear::Both,
            "none" => style.clear = Clear::None,
            _ => {}
        },
        "grid-template-columns" => {
            if let Some(template) = parse_grid_template(value) {
                style.grid_columns = template;
            }
        }
        "grid-template-rows" => {
            if let Some(template) = parse_grid_template(value) {
                style.grid_rows = template;
            }
        }
        "grid-template" => {
            if let Some((rows, columns)) = value.split_once('/') {
                if let Some(template) = parse_grid_template(rows.trim()) {
                    style.grid_rows = template;
                }
                if let Some(template) = parse_grid_template(columns.trim()) {
                    style.grid_columns = template;
                }
            } else if let Some(template) = parse_grid_template(value) {
                style.grid_rows = template;
            }
        }
        "grid-template-areas" => {
            if let Some(areas) = parse_grid_areas(value) {
                style.grid_areas = areas;
            }
        }
        "grid-area" => {
            if let Some(hash) = parse_grid_area_name(value) {
                style.grid_area = hash;
            }
        }
        "grid-column" => apply_grid_placement(style, value, true),
        "grid-row" => apply_grid_placement(style, value, false),
        "grid-auto-flow" => {
            let mut column = false;
            let mut dense = false;
            for token in value.split_whitespace() {
                match token.to_ascii_lowercase().as_str() {
                    "column" => column = true,
                    "dense" => dense = true,
                    "row" => column = false,
                    _ => {}
                }
            }
            style.grid_auto_flow = match (column, dense) {
                (true, true) => GridAutoFlow::DenseColumn,
                (true, false) => GridAutoFlow::Column,
                (false, true) => GridAutoFlow::DenseRow,
                (false, false) => GridAutoFlow::Row,
            };
        }
        "grid-column-start" => {
            if let Some(line) = parse_grid_line(value) {
                style.grid_item.column_start = line;
            }
        }
        "grid-column-end" => {
            if let Some(line) = parse_grid_line(value) {
                style.grid_item.column_end = line;
            }
        }
        "grid-row-start" => {
            if let Some(line) = parse_grid_line(value) {
                style.grid_item.row_start = line;
            }
        }
        "grid-row-end" => {
            if let Some(line) = parse_grid_line(value) {
                style.grid_item.row_end = line;
            }
        }
        "flex-direction" => match value.to_ascii_lowercase().as_str() {
            "row" => style.flex_direction = FlexDirection::Row,
            "row-reverse" => style.flex_direction = FlexDirection::RowReverse,
            "column" => style.flex_direction = FlexDirection::Column,
            "column-reverse" => style.flex_direction = FlexDirection::ColumnReverse,
            _ => {}
        },
        "flex-wrap" => match value.to_ascii_lowercase().as_str() {
            "nowrap" => style.flex_wrap = FlexWrap::NoWrap,
            "wrap" => style.flex_wrap = FlexWrap::Wrap,
            "wrap-reverse" => style.flex_wrap = FlexWrap::WrapReverse,
            _ => {}
        },
        "flex-flow" => {
            for token in value.split_whitespace() {
                match token.to_ascii_lowercase().as_str() {
                    "row" => style.flex_direction = FlexDirection::Row,
                    "row-reverse" => style.flex_direction = FlexDirection::RowReverse,
                    "column" => style.flex_direction = FlexDirection::Column,
                    "column-reverse" => style.flex_direction = FlexDirection::ColumnReverse,
                    "nowrap" => style.flex_wrap = FlexWrap::NoWrap,
                    "wrap" => style.flex_wrap = FlexWrap::Wrap,
                    "wrap-reverse" => style.flex_wrap = FlexWrap::WrapReverse,
                    _ => {}
                }
            }
        },
        "justify-content" => match value.to_ascii_lowercase().as_str() {
            "flex-start" | "start" | "left" => style.justify_content = JustifyContent::FlexStart,
            "flex-end" | "end" | "right" => style.justify_content = JustifyContent::FlexEnd,
            "center" => style.justify_content = JustifyContent::Center,
            "space-between" => style.justify_content = JustifyContent::SpaceBetween,
            "space-around" => style.justify_content = JustifyContent::SpaceAround,
            "space-evenly" => style.justify_content = JustifyContent::SpaceEvenly,
            _ => {}
        },
        "align-items" => match value.to_ascii_lowercase().as_str() {
            "stretch" => style.align_items = AlignItems::Stretch,
            "flex-start" | "start" => style.align_items = AlignItems::FlexStart,
            "flex-end" | "end" => style.align_items = AlignItems::FlexEnd,
            "center" => style.align_items = AlignItems::Center,
            _ => {}
        },
        "align-self" => match value.to_ascii_lowercase().as_str() {
            "auto" => style.align_self = None,
            "stretch" => style.align_self = Some(AlignItems::Stretch),
            "flex-start" | "start" => style.align_self = Some(AlignItems::FlexStart),
            "flex-end" | "end" => style.align_self = Some(AlignItems::FlexEnd),
            "center" => style.align_self = Some(AlignItems::Center),
            _ => {}
        },
        "justify-items" => {
            if let Some(justify) = parse_justify_items(value) {
                style.justify_items = justify;
            }
        }
        "justify-self" => {
            if let Some(justify) = parse_justify_self(value) {
                style.justify_self = justify;
            }
        }
        "place-items" => {
            let parts: Vec<&str> = value.split_whitespace().collect();
            if let Some(align) = parts.first().and_then(|token| parse_align_items(token)) {
                style.align_items = align;
            }
            if let Some(justify) = parts
                .get(1)
                .copied()
                .or_else(|| parts.first().copied())
                .and_then(parse_justify_items)
            {
                style.justify_items = justify;
            }
        }
        "place-self" => {
            let parts: Vec<&str> = value.split_whitespace().collect();
            if let Some(align) = parts.first().and_then(|token| parse_align_self(token)) {
                style.align_self = align;
            }
            if let Some(justify) = parts
                .get(1)
                .copied()
                .or_else(|| parts.first().copied())
                .and_then(parse_justify_self)
            {
                style.justify_self = justify;
            }
        }
        "order" => {
            if let Ok(order) = value.trim().parse::<i32>() {
                style.order = order.clamp(-1000, 1000);
            }
        }
        "gap" => {
            if let Some((row, column)) = parse_gap(value) {
                style.row_gap = row;
                style.column_gap = column;
            }
        }
        "row-gap" => {
            if let Some(px) = parse_length(value) {
                style.row_gap = px.max(0);
            }
        }
        "column-gap" => {
            if let Some(px) = parse_length(value) {
                style.column_gap = px.max(0);
            }
        }
        "flex-grow" => {
            if let Some(factor) = parse_flex_number(value) {
                style.flex_grow = factor;
            }
        }
        "flex-shrink" => {
            if let Some(factor) = parse_flex_number(value) {
                style.flex_shrink = factor;
            }
        }
        "flex-basis" => {
            if let Some(basis) = parse_flex_basis(value) {
                style.flex_basis = basis;
            }
        }
        "flex" => apply_flex_shorthand(style, value),
        "color" => {
            if let Some(color) = parse_color(value) {
                style.color = color;
            }
        }
        "background" => {
            let lower = value.trim().to_ascii_lowercase();
            if lower == "none" {
                style.background = None;
                style.background_image = None;
                style.background_url = ContentString::EMPTY;
            } else if let Some(gradient) = parse_linear_gradient(value) {
                style.background = None;
                style.background_image = Some(gradient);
                style.background_url = ContentString::EMPTY;
            } else if let Some(color) = parse_color(value) {
                style.background = Some(color);
                style.background_image = None;
                style.background_url = ContentString::EMPTY;
            } else if let Some(url) = parse_css_url(value) {
                style.background = None;
                style.background_image = None;
                style.background_url = url;
            }
        }
        "background-color" => {
            if let Some(gradient) = parse_linear_gradient(value) {
                style.background_image = Some(gradient);
            } else if let Some(color) = parse_color(value) {
                style.background = Some(color);
            }
        }
        "background-image" => {
            if let Some(gradient) = parse_linear_gradient(value) {
                style.background_image = Some(gradient);
            } else if let Some(url) = parse_css_url(value) {
                style.background_url = url;
            }
        }
        "background-repeat" => match value.trim().to_ascii_lowercase().as_str() {
            "repeat" => {
                style.background_repeat_x = true;
                style.background_repeat_y = true;
            }
            "repeat-x" => {
                style.background_repeat_x = true;
                style.background_repeat_y = false;
            }
            "repeat-y" => {
                style.background_repeat_x = false;
                style.background_repeat_y = true;
            }
            "no-repeat" => {
                style.background_repeat_x = false;
                style.background_repeat_y = false;
            }
            _ => {}
        },
        "background-size" => {
            if let Some(size) = parse_background_size(value) {
                style.background_size = size;
            }
        }
        "background-position" => {
            if let Some(position) = parse_background_position(value) {
                style.background_position = position;
            }
        }
        "background-clip" => match value.trim().to_ascii_lowercase().as_str() {
            "border-box" | "text" => style.background_clip = BackgroundClip::BorderBox,
            "padding-box" => style.background_clip = BackgroundClip::PaddingBox,
            "content-box" => style.background_clip = BackgroundClip::ContentBox,
            _ => {}
        },
        "object-fit" => match value.trim().to_ascii_lowercase().as_str() {
            "fill" => style.object_fit = ObjectFit::Fill,
            "contain" => style.object_fit = ObjectFit::Contain,
            "cover" => style.object_fit = ObjectFit::Cover,
            "none" => style.object_fit = ObjectFit::None,
            "scale-down" => style.object_fit = ObjectFit::ScaleDown,
            _ => {}
        },
        "object-position" => {
            if let Some(position) = parse_background_position(value) {
                style.object_position = position;
            }
        }
        "tab-size" => {
            let trimmed = value.trim();
            if let Ok(number) = trimmed.parse::<i32>() {
                if number >= 0 {
                    style.tab_size = TabSize::Spaces(number.min(64));
                }
            } else if let Some(length) = parse_length_unit(trimmed) {
                if let Length::Px(px) = length {
                    if px >= 0 {
                        style.tab_size = TabSize::Pixels(px);
                    }
                }
            }
        }
        "hyphens" => match value.trim().to_ascii_lowercase().as_str() {
            "none" => style.hyphens = Hyphens::None,
            "manual" | "auto" => style.hyphens = Hyphens::Manual,
            _ => {}
        },
        "box-shadow" => {
            style.box_shadow = parse_box_shadow(value);
        }
        "content" => {
            style.content = parse_content(value);
        }
        "text-shadow" => {
            style.text_shadow = parse_text_shadow(value);
        }
        "font-size" => {
            if let Some(scale) = parse_font_scale(value, parent_font_scale) {
                style.font_scale = scale;
            }
        }
        "font-family" => {
            let trimmed = value.trim();
            let lower = trimmed.to_ascii_lowercase();
            if lower == "inherit" {
                // Keep the inherited family list and its Mono/Proportional class.
            } else {
                style.font_family = if lower.contains("mono") || lower.contains("courier") {
                    FontFamily::Mono
                } else {
                    FontFamily::Proportional
                };
                style.font_family_css.set(trimmed);
            }
        }
        "font-weight" => {
            let lower = value.to_ascii_lowercase();
            if lower == "bold" || lower == "bolder" {
                style.font_weight = 700;
            } else if lower == "normal" {
                style.font_weight = 400;
            } else if lower == "lighter" {
                style.font_weight = 300;
            } else if let Ok(weight) = value.parse::<i32>() {
                style.font_weight = weight.clamp(100, 900);
            }
        }
        "font-style" => match value.to_ascii_lowercase().as_str() {
            "italic" | "oblique" => style.font_style = FontStyle::Italic,
            "normal" => style.font_style = FontStyle::Normal,
            _ => {}
        },
        "letter-spacing" => {
            style.letter_spacing = if value.eq_ignore_ascii_case("normal") {
                0
            } else {
                parse_length(value).unwrap_or(0)
            };
        }
        "word-spacing" => {
            style.word_spacing = if value.eq_ignore_ascii_case("normal") {
                0
            } else {
                parse_length(value).unwrap_or(0)
            };
        }
        "text-align" => match value.to_ascii_lowercase().as_str() {
            "left" | "start" => style.text_align = TextAlign::Left,
            "center" => style.text_align = TextAlign::Center,
            "right" | "end" => style.text_align = TextAlign::Right,
            "justify" => style.text_align = TextAlign::Justify,
            _ => {}
        },
        "direction" => match value.to_ascii_lowercase().as_str() {
            "ltr" => style.direction = Direction::Ltr,
            "rtl" => style.direction = Direction::Rtl,
            _ => {}
        },
        "unicode-bidi" => match value.to_ascii_lowercase().as_str() {
            "normal" => style.unicode_bidi = UnicodeBidi::Normal,
            "embed" => style.unicode_bidi = UnicodeBidi::Embed,
            "isolate" => style.unicode_bidi = UnicodeBidi::Isolate,
            "bidi-override" => style.unicode_bidi = UnicodeBidi::BidiOverride,
            "isolate-override" => style.unicode_bidi = UnicodeBidi::IsolateOverride,
            "plaintext" => style.unicode_bidi = UnicodeBidi::Plaintext,
            _ => {}
        },
        "text-transform" => match value.to_ascii_lowercase().as_str() {
            "uppercase" => style.text_transform = TextTransform::Uppercase,
            "lowercase" => style.text_transform = TextTransform::Lowercase,
            "capitalize" => style.text_transform = TextTransform::Capitalize,
            "none" => style.text_transform = TextTransform::None,
            _ => {}
        },
        "text-decoration" => {
            style.text_decoration = parse_text_decoration(value);
        }
        "text-decoration-line" => {
            let decoration = parse_text_decoration(value);
            style.text_decoration.underline = decoration.underline;
            style.text_decoration.line_through = decoration.line_through;
            style.text_decoration.overline = decoration.overline;
        }
        "text-decoration-color" => {
            if value.trim().eq_ignore_ascii_case("currentcolor") {
                style.text_decoration.color = None;
            } else if let Some(color) = parse_color(value) {
                style.text_decoration.color = Some(color);
            }
        }
        "text-decoration-style" => {
            if let Some(kind) = parse_text_decoration_style(value) {
                style.text_decoration.style = kind;
            }
        }
        "white-space" => match value.to_ascii_lowercase().as_str() {
            "normal" => style.white_space = WhiteSpace::Normal,
            "nowrap" => style.white_space = WhiteSpace::Nowrap,
            "pre" => style.white_space = WhiteSpace::Pre,
            "pre-wrap" => style.white_space = WhiteSpace::PreWrap,
            "pre-line" => style.white_space = WhiteSpace::PreLine,
            _ => {}
        },
        "visibility" => match value.to_ascii_lowercase().as_str() {
            "visible" => style.visibility = Visibility::Visible,
            "hidden" | "collapse" => style.visibility = Visibility::Hidden,
            _ => {}
        },
        "cursor" => {
            if let Some(cursor) = parse_cursor_value(value) {
                style.cursor = cursor;
            }
        }
        "pointer-events" => match value.trim().to_ascii_lowercase().as_str() {
            "none" => style.pointer_events = false,
            "auto" | "all" | "visiblepainted" | "visiblefill" | "visiblestroke"
            | "visible" | "painted" | "fill" | "stroke" => style.pointer_events = true,
            _ => {}
        },
        "word-break" => match value.to_ascii_lowercase().as_str() {
            "break-all" => style.word_break = WordBreak::BreakAll,
            "break-word" => {
                if style.word_break != WordBreak::BreakAll {
                    style.word_break = WordBreak::BreakWord;
                }
            }
            "normal" | "keep-all" => {
                if style.word_break == WordBreak::BreakAll {
                    style.word_break = WordBreak::Normal;
                }
            }
            _ => {}
        },
        "overflow-wrap" | "word-wrap" => match value.to_ascii_lowercase().as_str() {
            "normal" => {
                if style.word_break == WordBreak::BreakWord {
                    style.word_break = WordBreak::Normal;
                }
            }
            "break-word" | "anywhere" => {
                if style.word_break != WordBreak::BreakAll {
                    style.word_break = WordBreak::BreakWord;
                }
            }
            _ => {}
        },
        "line-height" => {
            if let Some(line_height) = parse_line_height(value) {
                style.line_height = line_height;
            }
        }
        "list-style" | "list-style-type" => {
            for token in value.to_ascii_lowercase().split_whitespace() {
                match token {
                    "none" => {
                        style.list_style = ListStyle::None;
                        break;
                    }
                    "disc" | "circle" | "square" => {
                        style.list_style = ListStyle::Disc;
                        break;
                    }
                    "decimal" | "decimal-leading-zero" => {
                        style.list_style = ListStyle::Decimal;
                        break;
                    }
                    _ => {}
                }
            }
        }
        "opacity" => {
            if let Ok(opacity) = value.trim().parse::<f32>() {
                if opacity.is_finite() {
                    style.opacity = (opacity.clamp(0.0, 1.0) * 100.0).round() as i32;
                }
            }
        }
        "text-indent" => {
            if let Some(px) = parse_length(value) {
                style.text_indent = px.max(0);
            }
        }
        "vertical-align" => {
            let lower = value.trim().to_ascii_lowercase();
            match lower.as_str() {
                "baseline" => style.vertical_align = VerticalAlign::Baseline,
                "top" | "text-top" => style.vertical_align = VerticalAlign::Top,
                "middle" => style.vertical_align = VerticalAlign::Middle,
                "bottom" | "text-bottom" => style.vertical_align = VerticalAlign::Bottom,
                _ => {
                    if let Some(px) = parse_length(&lower) {
                        style.vertical_align = VerticalAlign::Length(px);
                    } else if let Some(pct) = lower
                        .strip_suffix('%')
                        .and_then(|number| number.trim().parse::<i32>().ok())
                    {
                        style.vertical_align = VerticalAlign::Percent(pct);
                    }
                }
            }
        }
        "margin" => {
            if let Some((edges, percent, left_auto, right_auto)) =
                parse_margin(value, style.font_scale, style.root_font_scale)
            {
                style.margin = edges;
                style.margin_percent = percent;
                style.margin_left_auto = left_auto;
                style.margin_right_auto = right_auto;
            }
        }
        "padding" => {
            if let Some((edges, percent)) =
                parse_edges_units(value, style.font_scale, style.root_font_scale)
            {
                style.padding = edges;
                style.padding_percent = percent;
            }
        }
        "margin-top" => {
            set_edge_unit(
                &mut style.margin.top,
                &mut style.margin_percent.top,
                value,
                style.font_scale,
                style.root_font_scale,
            );
        }
        "margin-right" => {
            if value.eq_ignore_ascii_case("auto") {
                style.margin.right = 0;
                style.margin_percent.right = 0;
                style.margin_right_auto = true;
            } else if set_edge_unit(
                &mut style.margin.right,
                &mut style.margin_percent.right,
                value,
                style.font_scale,
                style.root_font_scale,
            ) {
                style.margin_right_auto = false;
            }
        }
        "margin-bottom" => {
            set_edge_unit(
                &mut style.margin.bottom,
                &mut style.margin_percent.bottom,
                value,
                style.font_scale,
                style.root_font_scale,
            );
        }
        "margin-left" => {
            if value.eq_ignore_ascii_case("auto") {
                style.margin.left = 0;
                style.margin_percent.left = 0;
                style.margin_left_auto = true;
            } else if set_edge_unit(
                &mut style.margin.left,
                &mut style.margin_percent.left,
                value,
                style.font_scale,
                style.root_font_scale,
            ) {
                style.margin_left_auto = false;
            }
        }
        "padding-top" => {
            set_edge_unit(
                &mut style.padding.top,
                &mut style.padding_percent.top,
                value,
                style.font_scale,
                style.root_font_scale,
            );
        }
        "padding-right" => {
            set_edge_unit(
                &mut style.padding.right,
                &mut style.padding_percent.right,
                value,
                style.font_scale,
                style.root_font_scale,
            );
        }
        "padding-bottom" => {
            set_edge_unit(
                &mut style.padding.bottom,
                &mut style.padding_percent.bottom,
                value,
                style.font_scale,
                style.root_font_scale,
            );
        }
        "padding-left" => {
            set_edge_unit(
                &mut style.padding.left,
                &mut style.padding_percent.left,
                value,
                style.font_scale,
                style.root_font_scale,
            );
        }
        "width" => {
            if value.eq_ignore_ascii_case("auto") {
                style.width = None;
            } else if let Some(length) = parse_length_unit(value) {
                style.width = Some(length);
            }
        }
        "min-width" => {
            if let Some(length) = parse_length_unit(value) {
                style.min_width = Some(length);
            }
        }
        "max-width" => {
            if let Some(length) = parse_length_unit(value) {
                style.max_width = Some(length);
            }
        }
        "height" => {
            if let Some(length) = parse_length_unit(value) {
                match length {
                    Length::Percent(pct) => {
                        style.height = None;
                        style.height_percent = Some(pct.max(0));
                        style.height_calc = None;
                        style.replaced_intrinsic_size = None;
                    }
                    Length::Px(px) => {
                        style.height = Some(px.max(0));
                        style.height_percent = None;
                        style.height_calc = None;
                        style.replaced_intrinsic_size = None;
                    }
                    Length::Calc { px, percent } if percent == 0 => {
                        style.height = Some(px.max(0));
                        style.height_percent = None;
                        style.height_calc = None;
                        style.replaced_intrinsic_size = None;
                    }
                    Length::Calc { px, percent } => {
                        style.height = None;
                        style.height_percent = None;
                        style.height_calc = Some(Length::Calc { px, percent });
                        style.replaced_intrinsic_size = None;
                    }
                    _ => {}
                }
            }
        }
        "box-sizing" => match value.to_ascii_lowercase().as_str() {
            "border-box" => style.box_sizing = BoxSizing::BorderBox,
            "content-box" => style.box_sizing = BoxSizing::ContentBox,
            _ => {}
        },
        "min-height" => {
            if let Some(px) = parse_length(value) {
                style.min_height = Some(px.max(0));
            }
        }
        "max-height" => {
            if let Some(px) = parse_length(value) {
                style.max_height = Some(px.max(0));
            }
        }
        "overflow" => {
            let parts: Vec<&str> = value.split_whitespace().collect();
            match parts.as_slice() {
                [one] => {
                    if let Some(overflow) = parse_overflow(one) {
                        style.overflow_x = overflow;
                        style.overflow_y = overflow;
                    }
                }
                [x, y] => {
                    if let (Some(x), Some(y)) = (parse_overflow(x), parse_overflow(y)) {
                        style.overflow_x = x;
                        style.overflow_y = y;
                    }
                }
                _ => {}
            }
        }
        "overflow-x" => {
            if let Some(overflow) = parse_overflow(value) {
                style.overflow_x = overflow;
            }
        }
        "overflow-y" => {
            if let Some(overflow) = parse_overflow(value) {
                style.overflow_y = overflow;
            }
        }
        "scrollbar-width" => {
            // universal.css hides every scrollbar with `* { scrollbar-width: none }`;
            // honor it so the engine does not paint a bar the page asked to hide.
            style.scrollbar_hidden = value.trim().eq_ignore_ascii_case("none");
        }
        "text-overflow" => match value.to_ascii_lowercase().as_str() {
            "ellipsis" => style.text_overflow = TextOverflow::Ellipsis,
            "clip" => style.text_overflow = TextOverflow::Clip,
            _ => {}
        },
        "border" => {
            if let Some((width, color, border_style)) = parse_border(value) {
                style.border = Edges {
                    top: width,
                    right: width,
                    bottom: width,
                    left: width,
                };
                if color.is_some() {
                    style.border_color = color;
                }
                if let Some(border_style) = border_style {
                    style.border_style = border_style;
                }
            }
        }
        "border-style" => {
            if let Some(border_style) = parse_border_style(value) {
                style.border_style = border_style;
            }
        }
        "border-top" => {
            apply_border_side(&mut style.border.top, &mut style.border_color, &mut style.border_style, value)
        }
        "border-right" => {
            apply_border_side(&mut style.border.right, &mut style.border_color, &mut style.border_style, value)
        }
        "border-bottom" => {
            apply_border_side(&mut style.border.bottom, &mut style.border_color, &mut style.border_style, value)
        }
        "border-left" => {
            apply_border_side(&mut style.border.left, &mut style.border_color, &mut style.border_style, value)
        }
        "border-width" => {
            if let Some(edges) = parse_edges(value) {
                style.border = edges;
            }
        }
        "border-color" => {
            if let Some(color) = parse_color(value) {
                style.border_color = Some(color);
            }
        }
        "border-top-width" => {
            if let Some(px) = parse_length(value) {
                style.border.top = px.max(0);
            }
        }
        "border-right-width" => {
            if let Some(px) = parse_length(value) {
                style.border.right = px.max(0);
            }
        }
        "border-bottom-width" => {
            if let Some(px) = parse_length(value) {
                style.border.bottom = px.max(0);
            }
        }
        "border-left-width" => {
            if let Some(px) = parse_length(value) {
                style.border.left = px.max(0);
            }
        }
        "border-top-color" => {
            if let Some(color) = parse_color(value) {
                style.border_colors[0] = Some(color);
            }
        }
        "border-right-color" => {
            if let Some(color) = parse_color(value) {
                style.border_colors[1] = Some(color);
            }
        }
        "border-bottom-color" => {
            if let Some(color) = parse_color(value) {
                style.border_colors[2] = Some(color);
            }
        }
        "border-left-color" => {
            if let Some(color) = parse_color(value) {
                style.border_colors[3] = Some(color);
            }
        }
        "border-top-style" => {
            if let Some(border_style) = parse_border_style(value) {
                style.border_styles[0] = Some(border_style);
            }
        }
        "border-right-style" => {
            if let Some(border_style) = parse_border_style(value) {
                style.border_styles[1] = Some(border_style);
            }
        }
        "border-bottom-style" => {
            if let Some(border_style) = parse_border_style(value) {
                style.border_styles[2] = Some(border_style);
            }
        }
        "border-left-style" => {
            if let Some(border_style) = parse_border_style(value) {
                style.border_styles[3] = Some(border_style);
            }
        }
        "border-radius" => {
            if let Some((radii, pct)) = parse_border_radius(value) {
                style.border_radius = radii;
                style.border_radius_pct = pct;
            }
        }
        "border-top-left-radius" => {
            if let Some((px, pct)) = parse_radius_token(value) {
                style.border_radius[0] = px;
                style.border_radius_pct[0] = pct;
            }
        }
        "border-top-right-radius" => {
            if let Some((px, pct)) = parse_radius_token(value) {
                style.border_radius[1] = px;
                style.border_radius_pct[1] = pct;
            }
        }
        "border-bottom-right-radius" => {
            if let Some((px, pct)) = parse_radius_token(value) {
                style.border_radius[2] = px;
                style.border_radius_pct[2] = pct;
            }
        }
        "border-bottom-left-radius" => {
            if let Some((px, pct)) = parse_radius_token(value) {
                style.border_radius[3] = px;
                style.border_radius_pct[3] = pct;
            }
        }
        "outline" => {
            if let Some((width, color, outline_style)) = parse_outline(value) {
                style.outline_width = width;
                if color.is_some() {
                    style.outline_color = color;
                }
                if let Some(outline_style) = outline_style {
                    style.outline_style = outline_style;
                }
            }
        }
        "outline-width" => {
            if let Some(px) = parse_length(value) {
                style.outline_width = px.max(0);
            }
        }
        "outline-style" => {
            if let Some(outline_style) = parse_border_style(value) {
                style.outline_style = outline_style;
            }
        }
        "outline-color" => {
            if let Some(color) = parse_color(value) {
                style.outline_color = Some(color);
            }
        }
        "outline-offset" => {
            if let Some(px) = parse_length(value) {
                style.outline_offset = px;
            }
        }
        "aspect-ratio" => {
            if let Some(ratio) = parse_aspect_ratio(value) {
                style.aspect_ratio = ratio;
                style.replaced_intrinsic_size = None;
            }
        }
        _ => {}
    }
}

/// Parse the `flex` shorthand: `1`, `1 0`, `1 0 auto`, `none`, `auto`, or a
/// single basis length (`10px`, `50%`) which keeps grow/shrink at 1.
fn apply_flex_shorthand(style: &mut ComputedStyle, value: &str) {
    let tokens: Vec<&str> = value.split_whitespace().collect();
    if tokens.is_empty() {
        return;
    }
    if tokens.len() == 1 {
        let lower = tokens[0].to_ascii_lowercase();
        match lower.as_str() {
            "none" => {
                style.flex_grow = 0;
                style.flex_shrink = 0;
                style.flex_basis = None;
            }
            "auto" => {
                style.flex_grow = 100;
                style.flex_shrink = 100;
                style.flex_basis = None;
            }
            _ => {
                if let Some(factor) = parse_flex_number(tokens[0]) {
                    style.flex_grow = factor;
                    style.flex_shrink = 100;
                    style.flex_basis = Some(Length::Px(0));
                } else if let Some(basis) = parse_flex_basis(tokens[0]) {
                    style.flex_grow = 100;
                    style.flex_shrink = 100;
                    style.flex_basis = basis;
                }
            }
        }
        return;
    }
    let mut grow_set = false;
    let mut shrink_set = false;
    for token in tokens {
        if let Some(factor) = parse_flex_number(token) {
            if !grow_set {
                style.flex_grow = factor;
                grow_set = true;
            } else if !shrink_set {
                style.flex_shrink = factor;
                shrink_set = true;
            }
        } else if let Some(basis) = parse_flex_basis(token) {
            style.flex_basis = basis;
        }
    }
}

/// Parse one `box-shadow`: offsets, optional blur/spread, and a colour.
fn parse_box_shadow(value: &str) -> Option<BoxShadow> {
    if value.eq_ignore_ascii_case("none") {
        return None;
    }
    let mut lengths: Vec<i32> = Vec::new();
    let mut color = None;
    for token in value.split_whitespace() {
        if token.eq_ignore_ascii_case("inset") {
            continue;
        }
        if let Some(parsed) = parse_length(token) {
            lengths.push(parsed);
        } else if let Some(parsed) = parse_color(token) {
            color = Some(parsed);
        }
    }
    if lengths.len() < 2 {
        return None;
    }
    Some(BoxShadow {
        dx: lengths[0],
        dy: lengths[1],
        blur: lengths.get(2).copied().unwrap_or(0).max(0),
        spread: lengths.get(3).copied().unwrap_or(0),
        color: color.unwrap_or(Color::BLACK),
    })
}

/// Parse `linear-gradient(...)` (to right/bottom or an angle; up to four stops).
fn parse_linear_gradient(value: &str) -> Option<LinearGradient> {
    let value = value.trim();
    let lower = value.to_ascii_lowercase();
    if !lower.starts_with("linear-gradient(") || !value.ends_with(')') {
        return None;
    }
    let inner = &value["linear-gradient(".len()..value.len() - 1];
    let parts: Vec<&str> = inner
        .split(',')
        .map(str::trim)
        .filter(|part| !part.is_empty())
        .collect();
    if parts.len() < 2 {
        return None;
    }
    let first = parts[0].to_ascii_lowercase();
    let mut horizontal = false;
    let mut start = 0;
    if first == "to right" || first == "90deg" {
        horizontal = true;
        start = 1;
    } else if first == "to left" || first == "270deg" {
        horizontal = true;
        start = 1;
    } else if matches!(first.as_str(), "to bottom" | "to top" | "180deg" | "0deg") {
        start = 1;
    }
    let colors: Vec<Color> = parts[start..]
        .iter()
        .filter_map(|part| parse_color(part.split_whitespace().next().unwrap_or("")))
        .collect();
    if colors.is_empty() {
        return None;
    }
    let count = colors.len().min(4);
    let mut stops = [None; 4];
    for (index, color) in colors.iter().take(count).enumerate() {
        let offset = if count <= 1 {
            0
        } else {
            (index * 100 / (count - 1)) as i32
        };
        stops[index] = Some(GradientStop {
            offset,
            color: *color,
        });
    }
    Some(LinearGradient {
        horizontal,
        stops,
        count: count as u8,
    })
}

fn parse_css_url(value: &str) -> Option<ContentString> {
    let value = value.trim();
    let lower = value.to_ascii_lowercase();
    if !lower.starts_with("url(") || !value.ends_with(')') {
        return None;
    }
    let inner = value["url(".len()..value.len() - 1].trim();
    let inner = inner.trim_matches(|ch| ch == '"' || ch == '\'');
    let mut out = ContentString::EMPTY;
    out.set(inner);
    if out.as_str().is_empty() {
        None
    } else {
        Some(out)
    }
}

fn parse_content(value: &str) -> ContentString {
    let value = value.trim();
    let mut out = ContentString::EMPTY;
    if value.eq_ignore_ascii_case("none") || value.eq_ignore_ascii_case("normal") {
        return out;
    }
    let text = if value.len() >= 2
        && ((value.starts_with('"') && value.ends_with('"'))
            || (value.starts_with('\'') && value.ends_with('\'')))
    {
        &value[1..value.len() - 1]
    } else {
        value
    };
    out.set(text);
    out
}

fn parse_text_shadow(value: &str) -> Option<TextShadow> {
    if value.eq_ignore_ascii_case("none") {
        return None;
    }
    let mut lengths: Vec<i32> = Vec::new();
    let mut color = None;
    for token in value.split_whitespace() {
        if let Some(parsed) = parse_length(token) {
            lengths.push(parsed);
        } else if let Some(parsed) = parse_color(token) {
            color = Some(parsed);
        }
    }
    if lengths.len() < 2 {
        return None;
    }
    Some(TextShadow {
        dx: lengths[0],
        dy: lengths[1],
        blur: lengths.get(2).copied().unwrap_or(0).max(0),
        color: color.unwrap_or(Color::BLACK),
    })
}

/// Split a CSS value on top-level separators, keeping function arguments
/// (`calc(300ms * 1)`, `cubic-bezier(.2,.9,.25,1.2)`) and quoted strings whole.
fn split_css_top_level(value: &str, separators: &[char]) -> Vec<String> {
    let mut out = Vec::new();
    let mut current = String::new();
    let mut depth = 0i32;
    let mut quote: Option<char> = None;
    for ch in value.chars() {
        if let Some(q) = quote {
            current.push(ch);
            if ch == q {
                quote = None;
            }
            continue;
        }
        match ch {
            '"' | '\'' => {
                quote = Some(ch);
                current.push(ch);
            }
            '(' => {
                depth += 1;
                current.push(ch);
            }
            ')' => {
                depth -= 1;
                current.push(ch);
            }
            _ if depth <= 0 && separators.contains(&ch) => {
                let token = current.trim().to_string();
                if !token.is_empty() {
                    out.push(token);
                }
                current.clear();
            }
            _ => current.push(ch),
        }
    }
    let token = current.trim().to_string();
    if !token.is_empty() {
        out.push(token);
    }
    out
}

fn parse_animation_list(value: &str) -> Vec<AnimationSpec> {
    split_css_top_level(value, &[','])
        .into_iter()
        .map(|item| parse_animation_item(&item))
        .collect()
}

fn parse_animation_item(item: &str) -> AnimationSpec {
    let mut spec = AnimationSpec::default();
    let mut name_set = false;
    let mut time_index = 0;
    for token in split_css_top_level(item, &[' ', '\t', '\n', '\r']) {
        let lower = token.to_ascii_lowercase();
        if let Some(timing) = parse_timing_function(&lower) {
            spec.timing = timing;
            continue;
        }
        if let Some(ms) = parse_css_time_ms(&token) {
            if time_index == 0 {
                spec.duration_ms = ms.max(0);
            } else if time_index == 1 {
                spec.delay_ms = ms;
            }
            time_index += 1;
            continue;
        }
        match lower.as_str() {
            "infinite" => {
                spec.iterations_milli = -1;
                continue;
            }
            "normal" => {
                spec.direction = AnimationDirection::Normal;
                continue;
            }
            "reverse" => {
                spec.direction = AnimationDirection::Reverse;
                continue;
            }
            "alternate" => {
                spec.direction = AnimationDirection::Alternate;
                continue;
            }
            "alternate-reverse" => {
                spec.direction = AnimationDirection::AlternateReverse;
                continue;
            }
            "forwards" => {
                spec.fill = AnimationFill::Forwards;
                continue;
            }
            "backwards" => {
                spec.fill = AnimationFill::Backwards;
                continue;
            }
            "both" => {
                spec.fill = AnimationFill::Both;
                continue;
            }
            "running" => {
                spec.play_state = AnimationPlayState::Running;
                continue;
            }
            "paused" => {
                spec.play_state = AnimationPlayState::Paused;
                continue;
            }
            "none" => {
                if !name_set {
                    spec.name = AnimationName::NONE;
                    name_set = true;
                } else {
                    spec.fill = AnimationFill::None;
                }
                continue;
            }
            _ => {}
        }
        if let Ok(count) = lower.parse::<f64>() {
            spec.iterations_milli = (count * 1000.0).round() as i32;
            continue;
        }
        if !name_set {
            spec.name = AnimationName::new(&token);
            name_set = true;
        }
    }
    spec
}

fn apply_animation_longhand(style: &mut ComputedStyle, property: &str, value: &str) {
    let items = split_css_top_level(value, &[',']);
    if items.is_empty() {
        return;
    }
    if style.animation_count == 0 {
        let count = items.len().min(MAX_CSS_ANIMATIONS);
        for index in 0..count {
            style.animations[index] = AnimationSpec::default();
        }
        style.animation_count = count as u8;
    }
    for (index, item) in items.iter().enumerate() {
        if index >= MAX_CSS_ANIMATIONS {
            break;
        }
        if index >= style.animation_count as usize {
            style.animations[index] = AnimationSpec::default();
            style.animation_count = (index + 1) as u8;
        }
        let token = item.trim();
        let lower = token.to_ascii_lowercase();
        let spec = &mut style.animations[index];
        match property {
            "animation-name" => {
                spec.name = if lower == "none" {
                    AnimationName::NONE
                } else {
                    AnimationName::new(token)
                };
            }
            "animation-duration" => {
                if let Some(ms) = parse_css_time_ms(token) {
                    spec.duration_ms = ms.max(0);
                }
            }
            "animation-delay" => {
                if let Some(ms) = parse_css_time_ms(token) {
                    spec.delay_ms = ms;
                }
            }
            "animation-timing-function" => {
                if let Some(timing) = parse_timing_function(&lower) {
                    spec.timing = timing;
                }
            }
            "animation-iteration-count" => {
                if lower == "infinite" {
                    spec.iterations_milli = -1;
                } else if let Ok(count) = lower.parse::<f64>() {
                    spec.iterations_milli = (count * 1000.0).round() as i32;
                }
            }
            "animation-direction" => match lower.as_str() {
                "normal" => spec.direction = AnimationDirection::Normal,
                "reverse" => spec.direction = AnimationDirection::Reverse,
                "alternate" => spec.direction = AnimationDirection::Alternate,
                "alternate-reverse" => spec.direction = AnimationDirection::AlternateReverse,
                _ => {}
            },
            "animation-fill-mode" => match lower.as_str() {
                "none" => spec.fill = AnimationFill::None,
                "forwards" => spec.fill = AnimationFill::Forwards,
                "backwards" => spec.fill = AnimationFill::Backwards,
                "both" => spec.fill = AnimationFill::Both,
                _ => {}
            },
            "animation-play-state" => match lower.as_str() {
                "running" => spec.play_state = AnimationPlayState::Running,
                "paused" => spec.play_state = AnimationPlayState::Paused,
                _ => {}
            },
            _ => {}
        }
    }
}

fn parse_transition_list(value: &str) -> Vec<TransitionSpec> {
    split_css_top_level(value, &[','])
        .into_iter()
        .map(|item| parse_transition_item(&item))
        .collect()
}

fn parse_transition_item(item: &str) -> TransitionSpec {
    let mut spec = TransitionSpec::default();
    let mut property_set = false;
    let mut time_index = 0;
    for token in split_css_top_level(item, &[' ', '\t', '\n', '\r']) {
        let lower = token.to_ascii_lowercase();
        if let Some(timing) = parse_timing_function(&lower) {
            spec.timing = timing;
            continue;
        }
        if let Some(ms) = parse_css_time_ms(&token) {
            if time_index == 0 {
                spec.duration_ms = ms.max(0);
            } else if time_index == 1 {
                spec.delay_ms = ms;
            }
            time_index += 1;
            continue;
        }
        if !property_set {
            spec.property = parse_transition_property(&lower);
            property_set = true;
        }
    }
    spec
}

fn parse_transition_property(name: &str) -> TransitionProperty {
    match name {
        "all" => TransitionProperty::All,
        "top" => TransitionProperty::Top,
        "right" => TransitionProperty::Right,
        "bottom" => TransitionProperty::Bottom,
        "left" => TransitionProperty::Left,
        "transform" => TransitionProperty::Transform,
        "opacity" => TransitionProperty::Opacity,
        _ => TransitionProperty::Other,
    }
}

fn apply_transition_longhand(style: &mut ComputedStyle, property: &str, value: &str) {
    let items = split_css_top_level(value, &[',']);
    if items.is_empty() {
        return;
    }
    if property == "transition-property"
        && items.len() == 1
        && items[0].trim().eq_ignore_ascii_case("none")
    {
        style.transition_count = 0;
        return;
    }
    let count = items.len().min(MAX_CSS_TRANSITIONS);
    if style.transition_count == 0 {
        for index in 0..count {
            style.transitions[index] = TransitionSpec::default();
        }
        style.transition_count = count as u8;
    } else if (style.transition_count as usize) < count {
        for index in style.transition_count as usize..count {
            style.transitions[index] = TransitionSpec::default();
        }
        style.transition_count = count as u8;
    }
    for (index, item) in items.iter().enumerate() {
        if index >= MAX_CSS_TRANSITIONS {
            break;
        }
        if index >= style.transition_count as usize {
            style.transitions[index] = TransitionSpec::default();
            style.transition_count = (index + 1) as u8;
        }
        let lower = item.trim().to_ascii_lowercase();
        let spec = &mut style.transitions[index];
        match property {
            "transition-property" => spec.property = parse_transition_property(&lower),
            "transition-duration" => {
                if let Some(ms) = parse_css_time_ms(&lower) {
                    spec.duration_ms = ms.max(0);
                }
            }
            "transition-delay" => {
                if let Some(ms) = parse_css_time_ms(&lower) {
                    spec.delay_ms = ms;
                }
            }
            "transition-timing-function" => {
                if let Some(timing) = parse_timing_function(&lower) {
                    spec.timing = timing;
                }
            }
            _ => {}
        }
    }
}

fn parse_timing_function(token: &str) -> Option<TimingFunction> {
    match token {
        "ease" => Some(TimingFunction::Ease),
        "linear" => Some(TimingFunction::Linear),
        "ease-in" => Some(TimingFunction::EaseIn),
        "ease-out" => Some(TimingFunction::EaseOut),
        "ease-in-out" => Some(TimingFunction::EaseInOut),
        "step-start" => Some(TimingFunction::Steps(1, false)),
        "step-end" => Some(TimingFunction::Steps(1, true)),
        _ => {
            if let Some(inner) = token
                .strip_prefix("cubic-bezier(")
                .and_then(|rest| rest.strip_suffix(')'))
            {
                let parts: Vec<f64> = inner
                    .split(',')
                    .map(|part| part.trim().parse::<f64>().ok())
                    .collect::<Option<Vec<f64>>>()?;
                if parts.len() != 4 {
                    return None;
                }
                return Some(TimingFunction::CubicBezier(
                    (parts[0] * 1000.0).round() as i32,
                    (parts[1] * 1000.0).round() as i32,
                    (parts[2] * 1000.0).round() as i32,
                    (parts[3] * 1000.0).round() as i32,
                ));
            }
            if let Some(inner) = token
                .strip_prefix("steps(")
                .and_then(|rest| rest.strip_suffix(')'))
            {
                let mut parts = inner.split(',').map(|part| part.trim());
                let steps = parts.next()?.parse::<i32>().ok()?;
                let jump = parts.next().unwrap_or("end");
                let end = !matches!(jump, "start" | "jump-start");
                return Some(TimingFunction::Steps(steps.max(1), end));
            }
            None
        }
    }
}

/// Parse a CSS time (`300ms`, `.7s`) or a `calc()` over times and numbers,
/// returning milliseconds. A unitless non-zero value is not a time.
fn parse_css_time_ms(token: &str) -> Option<i32> {
    let trimmed = token.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    if let Some(inner) = lower
        .strip_prefix("calc(")
        .and_then(|rest| rest.strip_suffix(')'))
    {
        return eval_time_calc(inner);
    }
    if let Some(number) = lower.strip_suffix("ms") {
        return number
            .trim()
            .parse::<f64>()
            .ok()
            .map(|value| value.round() as i32);
    }
    if let Some(number) = lower.strip_suffix('s') {
        return number
            .trim()
            .parse::<f64>()
            .ok()
            .map(|value| (value * 1000.0).round() as i32);
    }
    None
}

#[derive(Clone, Copy)]
struct TimeValue {
    value: f64,
    /// True when `value` is milliseconds; false when dimensionless.
    is_time: bool,
}

struct TimeCalcParser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

fn eval_time_calc(inner: &str) -> Option<i32> {
    let mut parser = TimeCalcParser {
        bytes: inner.as_bytes(),
        pos: 0,
    };
    let value = parser.expression()?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() || !value.is_time {
        return None;
    }
    Some(value.value.round() as i32)
}

impl<'a> TimeCalcParser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn peek(&mut self) -> Option<u8> {
        self.skip_ws();
        self.bytes.get(self.pos).copied()
    }

    fn expression(&mut self) -> Option<TimeValue> {
        let mut left = self.term()?;
        loop {
            match self.peek() {
                Some(b'+') => {
                    self.pos += 1;
                    let right = self.term()?;
                    if left.is_time != right.is_time {
                        return None;
                    }
                    left.value += right.value;
                }
                Some(b'-') => {
                    self.pos += 1;
                    let right = self.term()?;
                    if left.is_time != right.is_time {
                        return None;
                    }
                    left.value -= right.value;
                }
                _ => break,
            }
        }
        Some(left)
    }

    fn term(&mut self) -> Option<TimeValue> {
        let mut left = self.factor()?;
        loop {
            match self.peek() {
                Some(b'*') => {
                    self.pos += 1;
                    let right = self.factor()?;
                    if left.is_time && right.is_time {
                        return None;
                    }
                    left = TimeValue {
                        value: left.value * right.value,
                        is_time: left.is_time || right.is_time,
                    };
                }
                Some(b'/') => {
                    self.pos += 1;
                    let right = self.factor()?;
                    if right.value == 0.0 || right.is_time {
                        return None;
                    }
                    left = TimeValue {
                        value: left.value / right.value,
                        is_time: left.is_time,
                    };
                }
                _ => break,
            }
        }
        Some(left)
    }

    fn factor(&mut self) -> Option<TimeValue> {
        match self.peek()? {
            b'(' => {
                self.pos += 1;
                let value = self.expression()?;
                if self.peek() != Some(b')') {
                    return None;
                }
                self.pos += 1;
                Some(value)
            }
            b'-' => {
                self.pos += 1;
                let mut value = self.factor()?;
                value.value = -value.value;
                Some(value)
            }
            b'+' => {
                self.pos += 1;
                self.factor()
            }
            _ => self.number_or_time(),
        }
    }

    fn number_or_time(&mut self) -> Option<TimeValue> {
        self.skip_ws();
        let start = self.pos;
        while self.pos < self.bytes.len() {
            let byte = self.bytes[self.pos];
            if byte.is_ascii_digit() || byte == b'.' {
                self.pos += 1;
            } else {
                break;
            }
        }
        if self.pos == start {
            return None;
        }
        let number: f64 = std::str::from_utf8(&self.bytes[start..self.pos])
            .ok()?
            .parse()
            .ok()?;
        let unit_start = self.pos;
        while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_alphabetic() {
            self.pos += 1;
        }
        let unit = std::str::from_utf8(&self.bytes[unit_start..self.pos])
            .ok()?
            .to_ascii_lowercase();
        match unit.as_str() {
            "" => Some(TimeValue {
                value: number,
                is_time: false,
            }),
            "ms" => Some(TimeValue {
                value: number,
                is_time: true,
            }),
            "s" => Some(TimeValue {
                value: number * 1000.0,
                is_time: true,
            }),
            _ => None,
        }
    }
}

/// Parse a full `transform` list: `translate`, `translateX`, `translateY`,
/// `scale`, `scaleX`, `scaleY` and `rotate`. Arguments accept `calc()` and
/// resolved custom properties; `none` is the identity list.
pub fn parse_transform_list(value: &str) -> TransformList {
    let mut list = TransformList::default();
    let value = value.trim();
    if value.is_empty() || value.eq_ignore_ascii_case("none") {
        return list;
    }
    let bytes = value.as_bytes();
    let mut index = 0usize;
    while index < bytes.len() {
        while index < bytes.len()
            && (bytes[index].is_ascii_whitespace() || bytes[index] == b',')
        {
            index += 1;
        }
        if index >= bytes.len() {
            break;
        }
        let name_start = index;
        while index < bytes.len()
            && (bytes[index].is_ascii_alphabetic() || bytes[index] == b'-')
        {
            index += 1;
        }
        if index >= bytes.len() || bytes[index] != b'(' {
            break;
        }
        let name = value[name_start..index].to_ascii_lowercase();
        let open = index;
        let mut depth = 0i32;
        while index < bytes.len() {
            match bytes[index] {
                b'(' => depth += 1,
                b')' => {
                    depth -= 1;
                    if depth == 0 {
                        break;
                    }
                }
                _ => {}
            }
            index += 1;
        }
        if index >= bytes.len() {
            break;
        }
        let inner = &value[open + 1..index];
        index += 1;
        let args = split_css_top_level(inner, &[',']);
        let op = match name.as_str() {
            "translate" => {
                let x = args.first().and_then(|v| parse_translate_milli_px(v));
                let y = args
                    .get(1)
                    .and_then(|v| parse_translate_milli_px(v))
                    .unwrap_or(0);
                x.map(|x| TransformOp::Translate { x, y })
            }
            "translatex" => args
                .first()
                .and_then(|v| parse_translate_milli_px(v))
                .map(|x| TransformOp::Translate { x, y: 0 }),
            "translatey" => args
                .first()
                .and_then(|v| parse_translate_milli_px(v))
                .map(|y| TransformOp::Translate { x: 0, y }),
            "scale" => {
                let sx = args.first().and_then(|v| parse_scale_milli(v));
                let sy = match args.get(1) {
                    Some(v) => parse_scale_milli(v),
                    None => sx,
                };
                match (sx, sy) {
                    (Some(x), Some(y)) => Some(TransformOp::Scale { x, y }),
                    _ => None,
                }
            }
            "scalex" => args
                .first()
                .and_then(|v| parse_scale_milli(v))
                .map(|x| TransformOp::Scale { x, y: 1000 }),
            "scaley" => args
                .first()
                .and_then(|v| parse_scale_milli(v))
                .map(|y| TransformOp::Scale { x: 1000, y }),
            "rotate" => args
                .first()
                .and_then(|v| eval_css_angle_deg(v))
                .map(|deg| TransformOp::Rotate((deg * 1000.0).round() as i32)),
            _ => None,
        };
        if let Some(op) = op {
            list.push(op);
        }
    }
    list
}

/// Parse `transform-origin` (one or two lengths/percentages or keywords) into
/// its x and y components; default `50% 50%`.
pub fn parse_transform_origin(value: &str) -> (Length, Length) {
    let default = (Length::Percent(50), Length::Percent(50));
    let tokens = split_css_top_level(value.trim(), &[' ', '\t', '\n', '\r']);
    if tokens.is_empty() {
        return default;
    }
    let axis = |token: &str, vertical: bool| -> Option<Length> {
        match token.trim().to_ascii_lowercase().as_str() {
            "left" => Some(Length::Percent(0)),
            "center" => Some(Length::Percent(50)),
            "right" => Some(Length::Percent(100)),
            "top" if vertical => Some(Length::Percent(0)),
            "bottom" if vertical => Some(Length::Percent(100)),
            other => parse_length_unit(other),
        }
    };
    let x = axis(&tokens[0], false).unwrap_or(Length::Percent(50));
    let y = match tokens.get(1) {
        Some(token) => axis(token, true).unwrap_or(Length::Percent(50)),
        None => Length::Percent(50),
    };
    (x, y)
}

/// A translate argument in thousandths of a pixel (`10px`, `0`, `calc(...)`).
fn parse_translate_milli_px(value: &str) -> Option<i32> {
    let trimmed = value.trim().to_ascii_lowercase();
    if trimmed.starts_with("calc(") && trimmed.ends_with(')') {
        let inner = &trimmed[5..trimmed.len() - 1];
        return match eval_calc_expression(inner)? {
            CalcValue::Length {
                px,
                pct,
                em,
                rem,
            } if pct == 0.0 && em == 0.0 && rem == 0.0 => Some((px * 1000.0).round() as i32),
            CalcValue::Number(number) if number == 0.0 => Some(0),
            _ => None,
        };
    }
    parse_length(&trimmed).map(|px| px * 1000)
}

/// A scale argument in thousandths (1000 = 1), accepting `calc()`.
fn parse_scale_milli(value: &str) -> Option<i32> {
    let trimmed = value.trim();
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("calc(") && trimmed.ends_with(')') {
        let inner = &trimmed[5..trimmed.len() - 1];
        return match eval_calc_expression(inner)? {
            CalcValue::Number(number) => Some((number * 1000.0).round() as i32),
            _ => None,
        };
    }
    trimmed
        .parse::<f64>()
        .ok()
        .filter(|number| number.is_finite())
        .map(|number| (number * 1000.0).round() as i32)
}

/// A rotate argument in degrees, accepting `calc()` and `deg`/`rad`/`turn`/
/// `grad` units.
fn eval_css_angle_deg(value: &str) -> Option<f64> {
    let trimmed = value.trim();
    let lower = trimmed.to_ascii_lowercase();
    let inner = if lower.starts_with("calc(") && trimmed.ends_with(')') {
        &trimmed[5..trimmed.len() - 1]
    } else {
        trimmed
    };
    match eval_calc_expression(inner)? {
        CalcValue::Angle(deg) => Some(deg),
        CalcValue::Number(number) if number == 0.0 => Some(0.0),
        _ => None,
    }
}

fn parse_transform_translate(value: &str) -> Option<(i32, i32)> {
    let value = value.trim();
    if value.eq_ignore_ascii_case("none") {
        return None;
    }
    let lower = value.to_ascii_lowercase();
    if let Some(inner) = lower
        .strip_prefix("translate(")
        .and_then(|rest| rest.strip_suffix(')'))
    {
        let parts: Vec<i32> = inner
            .split(|ch: char| ch == ',' || ch.is_ascii_whitespace())
            .filter(|part| !part.is_empty())
            .map(parse_length)
            .collect::<Option<Vec<i32>>>()?;
        if parts.len() == 1 {
            return Some((parts[0], 0));
        }
        if parts.len() >= 2 {
            return Some((parts[0], parts[1]));
        }
    }
    if let Some(inner) = lower
        .strip_prefix("translatex(")
        .and_then(|rest| rest.strip_suffix(')'))
    {
        return parse_length(inner.trim()).map(|dx| (dx, 0));
    }
    if let Some(inner) = lower
        .strip_prefix("translatey(")
        .and_then(|rest| rest.strip_suffix(')'))
    {
        return parse_length(inner.trim()).map(|dy| (0, dy));
    }
    None
}

fn parse_flex_number(value: &str) -> Option<i32> {
    let value = value.trim();
    if value.is_empty() {
        return None;
    }
    let parsed = value.parse::<f32>().ok()?;
    if !parsed.is_finite() || parsed < 0.0 {
        return None;
    }
    Some((parsed * 100.0).round() as i32)
}

fn parse_flex_basis(value: &str) -> Option<Option<Length>> {
    let lower = value.trim().to_ascii_lowercase();
    if lower == "auto" || lower == "content" {
        return Some(None);
    }
    parse_length_unit(value).map(Some)
}

/// Parse `line-height`: `normal`, a unitless multiplier or a `px` length.
fn parse_line_height(value: &str) -> Option<LineHeight> {
    let value = value.trim();
    if value.eq_ignore_ascii_case("normal") {
        return Some(LineHeight::Normal);
    }
    if value.ends_with("px") {
        return parse_length(value).map(|px| LineHeight::Px(px.max(0)));
    }
    if value == "0" {
        return Some(LineHeight::Px(0));
    }
    let factor = value.parse::<f32>().ok()?;
    if !factor.is_finite() || factor < 0.0 {
        return None;
    }
    Some(LineHeight::Factor((factor * 100.0).round() as i32))
}

fn parse_background_size(value: &str) -> Option<BackgroundSize> {
    let lower = value.trim().to_ascii_lowercase();
    if lower == "cover" {
        return Some(BackgroundSize::Cover);
    }
    if lower == "contain" {
        return Some(BackgroundSize::Contain);
    }
    let parts: Vec<&str> = lower.split_whitespace().collect();
    if parts.is_empty() || parts.len() > 2 {
        return None;
    }
    let component = |token: &str| -> Option<Option<Length>> {
        if token == "auto" {
            Some(None)
        } else {
            parse_length_unit(token).map(Some)
        }
    };
    let width = component(parts[0])?;
    let height = match parts.get(1) {
        Some(token) => component(token)?,
        None => None,
    };
    Some(BackgroundSize::Explicit { width, height })
}

fn background_axis_length(token: &str, horizontal: bool) -> Option<Length> {
    match token.trim().to_ascii_lowercase().as_str() {
        "center" => Some(Length::Percent(50)),
        "left" if horizontal => Some(Length::Percent(0)),
        "right" if horizontal => Some(Length::Percent(100)),
        "top" if !horizontal => Some(Length::Percent(0)),
        "bottom" if !horizontal => Some(Length::Percent(100)),
        "left" | "right" | "top" | "bottom" => None,
        _ => parse_length_unit(token),
    }
}

fn parse_background_position(value: &str) -> Option<(Length, Length)> {
    let parts: Vec<&str> = value.split_whitespace().collect();
    match parts.as_slice() {
        [single] => {
            let lower = single.to_ascii_lowercase();
            if lower == "top" || lower == "bottom" {
                Some((
                    Length::Percent(50),
                    background_axis_length(single, false)?,
                ))
            } else {
                Some((
                    background_axis_length(single, true)?,
                    Length::Percent(50),
                ))
            }
        }
        [first, second] => {
            let first_lower = first.to_ascii_lowercase();
            if first_lower == "top" || first_lower == "bottom" {
                Some((
                    background_axis_length(second, true)?,
                    background_axis_length(first, false)?,
                ))
            } else {
                Some((
                    background_axis_length(first, true)?,
                    background_axis_length(second, false)?,
                ))
            }
        }
        _ => None,
    }
}

fn parse_gap(value: &str) -> Option<(i32, i32)> {
    let values: Vec<i32> = value
        .split_whitespace()
        .map(parse_length)
        .collect::<Option<Vec<i32>>>()?;
    match values.as_slice() {
        [both] => Some(((*both).max(0), (*both).max(0))),
        [row, column] => Some(((*row).max(0), (*column).max(0))),
        _ => None,
    }
}

fn default_display(tag: &str) -> Display {
    match tag {
        "head" | "style" | "script" | "meta" | "link" | "title" | "base" | "noscript"
        | "template" => Display::None,
        "html" | "body" | "div" | "p" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "ul"
        | "ol" | "li" | "section" | "article" | "header" | "footer" | "main" | "nav"
        | "aside" | "form" | "table" | "thead" | "tbody" | "tfoot" | "td" | "th"
        | "pre" | "blockquote" | "figure" | "figcaption" | "dl" | "dt" | "dd" | "hr" => {
            Display::Block
        }
        "tr" => Display::Flex,
        _ => Display::Inline,
    }
}

/// Parse a CSS colour: named colours, `#rgb[a]`/`#rrggbb[aa]` and `rgb[a]()`.
fn parse_color_mix(value: &str) -> Option<Color> {
    let value = value.trim();
    let lower = value.to_ascii_lowercase();
    if !lower.starts_with("color-mix(") || !value.ends_with(')') {
        return None;
    }
    let inner = &value["color-mix(".len()..value.len() - 1];
    let parts = split_css_top_level(inner, &[',']);
    if parts.len() < 3 || parts.len() > 3 {
        // Only the two-colour form is implemented; silently dropping
        // further stops would paint a colour the author never asked for.
        return None;
    }
    let color_space = parts[0].trim().to_ascii_lowercase();
    if color_space != "in srgb" {
        return None;
    }

    fn color_stop(part: &str) -> Option<(Color, Option<f64>)> {
        let part = part.trim();
        if part.is_empty() {
            return None;
        }
        let mut percentage = None;
        let mut color_text = part;
        if let Some(last_space) = part.rfind(char::is_whitespace) {
            // Slice on the whitespace char's own byte length: `+ 1` splits
            // (and panics inside) multi-byte whitespace such as U+00A0.
            let ws_len = part[last_space..]
                .chars()
                .next()
                .map_or(1, |ch| ch.len_utf8());
            let last = &part[last_space + ws_len..];
            if last.ends_with('%') {
                if let Ok(parsed) = last[..last.len() - 1].parse::<f64>() {
                    // Out-of-range or non-finite percentages (NaN% parses
                    // as f64) must not become extrapolation weights.
                    if !parsed.is_finite() || !(0.0..=100.0).contains(&parsed) {
                        return None;
                    }
                    percentage = Some(parsed);
                    color_text = part[..last_space].trim();
                }
            }
        }
        Some((parse_color(color_text)?, percentage))
    }

    let (first, first_pct) = color_stop(&parts[1])?;
    let (second, second_pct) = color_stop(&parts[2])?;
    // Per spec, when both percentages are present their weights normalise
    // to sum 1 and the result alpha is scaled by min(sum, 100)/100 (two
    // 25% stops mix at half opacity, not fully opaque). A single or absent
    // percentage already sums to 100, so its multiplier is 1.
    let (w1, w2, alpha_multiplier) = match (first_pct, second_pct) {
        (Some(a), Some(b)) if a + b > 0.0 => {
            (a / (a + b), b / (a + b), ((a + b) / 100.0).min(1.0))
        }
        (Some(a), None) => (a / 100.0, (100.0 - a) / 100.0, 1.0),
        (None, Some(b)) => ((100.0 - b) / 100.0, b / 100.0, 1.0),
        _ => (0.5, 0.5, 1.0),
    };

    let a1 = first.a as f64 / 255.0;
    let a2 = second.a as f64 / 255.0;
    let premul = |channel: u8, alpha: f64| channel as f64 * alpha;
    let mix_premul = |c1: u8, c2: u8, p1: f64, p2: f64| {
        premul(c1, a1) * p1 + premul(c2, a2) * p2
    };
    let mix_alpha = a1 * w1 + a2 * w2;
    let mix_channel = |mixed: f64| {
        if mix_alpha <= 0.0001 {
            0
        } else {
            (mixed / mix_alpha).round().clamp(0.0, 255.0) as u8
        }
    };

    Some(Color {
        r: mix_channel(mix_premul(first.r, second.r, w1, w2)),
        g: mix_channel(mix_premul(first.g, second.g, w1, w2)),
        b: mix_channel(mix_premul(first.b, second.b, w1, w2)),
        a: (mix_alpha * alpha_multiplier * 255.0).round().clamp(0.0, 255.0) as u8,
    })
}

pub fn parse_color(value: &str) -> Option<Color> {
    let value = value.trim();
    let lower = value.to_ascii_lowercase();
    if lower.starts_with("color-mix(") {
        return parse_color_mix(value);
    }
    if lower == "transparent" {
        return Some(Color::TRANSPARENT);
    }
    if let Some(color) = named_color(&lower) {
        return Some(color);
    }
    if let Some(hex) = value.strip_prefix('#') {
        let digits: Vec<char> = hex.chars().collect();
        let parse = |range: std::ops::Range<usize>| -> Option<u8> {
            let text: String = digits[range].iter().collect();
            u8::from_str_radix(&text, 16).ok()
        };
        return match digits.len() {
            3 => Some(Color::rgba(
                parse(0..1)? * 17,
                parse(1..2)? * 17,
                parse(2..3)? * 17,
                255,
            )),
            4 => Some(Color::rgba(
                parse(0..1)? * 17,
                parse(1..2)? * 17,
                parse(2..3)? * 17,
                parse(3..4)? * 17,
            )),
            6 => Some(Color::rgba(
                parse(0..2)?,
                parse(2..4)?,
                parse(4..6)?,
                255,
            )),
            8 => Some(Color::rgba(
                parse(0..2)?,
                parse(2..4)?,
                parse(4..6)?,
                parse(6..8)?,
            )),
            _ => None,
        };
    }
    if let Some(open) = value.find('(') {
        let name = value[..open].trim().to_ascii_lowercase();
        let inner = value[open + 1..].strip_suffix(')')?;
        let parts: Vec<&str> = inner
            .split(|ch: char| ch == ',' || ch == '/' || ch.is_ascii_whitespace())
            .filter(|part| !part.is_empty())
            .collect();
        if parts.len() < 3 {
            return None;
        }
        let alpha = if parts.len() >= 4 {
            parse_alpha(parts[3])?
        } else {
            255
        };
        match name.as_str() {
            "rgb" | "rgba" => {
                let channel = |text: &str| -> Option<u8> {
                    if let Some(percent) = text.strip_suffix('%') {
                        let value = percent.trim().parse::<f32>().ok()?;
                        Some(((value * 255.0) / 100.0).round().clamp(0.0, 255.0) as u8)
                    } else {
                        let value = text.trim().parse::<f32>().ok()?;
                        Some(value.round().clamp(0.0, 255.0) as u8)
                    }
                };
                let r = channel(parts[0])?;
                let g = channel(parts[1])?;
                let b = channel(parts[2])?;
                return Some(Color::rgba(r, g, b, alpha));
            }
            "hsl" | "hsla" => {
                let hue = parse_hue(parts[0])?;
                let saturation = parse_percentage(parts[1])?;
                let lightness = parse_percentage(parts[2])?;
                let (r, g, b) = hsl_to_rgb(hue, saturation, lightness);
                return Some(Color::rgba(r, g, b, alpha));
            }
            _ => return None,
        }
    }
    None
}

fn parse_alpha(text: &str) -> Option<u8> {
    let text = text.trim();
    let value = if let Some(percent) = text.strip_suffix('%') {
        percent.trim().parse::<f32>().ok()? / 100.0
    } else {
        text.parse::<f32>().ok()?
    };
    if !value.is_finite() {
        return None;
    }
    Some((value * 255.0).round().clamp(0.0, 255.0) as u8)
}

fn parse_percentage(text: &str) -> Option<f32> {
    let text = text.trim();
    let value = if let Some(percent) = text.strip_suffix('%') {
        percent.trim().parse::<f32>().ok()?
    } else {
        text.parse::<f32>().ok()?
    };
    if !value.is_finite() {
        return None;
    }
    Some(value.clamp(0.0, 100.0))
}

fn parse_hue(text: &str) -> Option<f32> {
    let lower = text.trim().to_ascii_lowercase();
    let (number, multiplier) = if let Some(deg) = lower.strip_suffix("deg") {
        (deg.parse::<f32>().ok()?, 1.0)
    } else if let Some(turn) = lower.strip_suffix("turn") {
        (turn.parse::<f32>().ok()?, 360.0)
    } else if let Some(grad) = lower.strip_suffix("grad") {
        (grad.parse::<f32>().ok()?, 0.9)
    } else if let Some(rad) = lower.strip_suffix("rad") {
        (
            rad.parse::<f32>().ok()?,
            180.0 / std::f32::consts::PI,
        )
    } else {
        (lower.parse::<f32>().ok()?, 1.0)
    };
    if !number.is_finite() {
        return None;
    }
    Some((number * multiplier).rem_euclid(360.0))
}

fn hsl_to_rgb(hue: f32, saturation: f32, lightness: f32) -> (u8, u8, u8) {
    let h = hue.rem_euclid(360.0) / 360.0;
    let s = (saturation / 100.0).clamp(0.0, 1.0);
    let l = (lightness / 100.0).clamp(0.0, 1.0);
    if s == 0.0 {
        let value = (l * 255.0).round().clamp(0.0, 255.0) as u8;
        return (value, value, value);
    }
    let q = if l < 0.5 { l * (1.0 + s) } else { l + s - l * s };
    let p = 2.0 * l - q;
    let channel = |t: f32| -> f32 {
        let t = if t < 0.0 {
            t + 1.0
        } else if t > 1.0 {
            t - 1.0
        } else {
            t
        };
        if t < 1.0 / 6.0 {
            p + (q - p) * 6.0 * t
        } else if t < 0.5 {
            q
        } else if t < 2.0 / 3.0 {
            p + (q - p) * (2.0 / 3.0 - t) * 6.0
        } else {
            p
        }
    };
    let to_byte = |value: f32| -> u8 { (value * 255.0).round().clamp(0.0, 255.0) as u8 };
    (
        to_byte(channel(h + 1.0 / 3.0)),
        to_byte(channel(h)),
        to_byte(channel(h - 1.0 / 3.0)),
    )
}

fn named_color(name: &str) -> Option<Color> {
    let rgb = |hex: u32| {
        Color::rgba(
            ((hex >> 16) & 0xFF) as u8,
            ((hex >> 8) & 0xFF) as u8,
            (hex & 0xFF) as u8,
            255,
        )
    };
    Some(match name {
        "aliceblue" => rgb(0xF0F8FF),
        "antiquewhite" => rgb(0xFAEBD7),
        "aqua" | "cyan" => rgb(0x00FFFF),
        "aquamarine" => rgb(0x7FFFD4),
        "azure" => rgb(0xF0FFFF),
        "beige" => rgb(0xF5F5DC),
        "bisque" => rgb(0xFFE4C4),
        "black" => rgb(0x000000),
        "blanchedalmond" => rgb(0xFFEBCD),
        "blue" => rgb(0x0000FF),
        "blueviolet" => rgb(0x8A2BE2),
        "brown" => rgb(0xA52A2A),
        "burlywood" => rgb(0xDEB887),
        "cadetblue" => rgb(0x5F9EA0),
        "chartreuse" => rgb(0x7FFF00),
        "chocolate" => rgb(0xD2691E),
        "coral" => rgb(0xFF7F50),
        "cornflowerblue" => rgb(0x6495ED),
        "cornsilk" => rgb(0xFFF8DC),
        "crimson" => rgb(0xDC143C),
        "darkblue" => rgb(0x00008B),
        "darkcyan" => rgb(0x008B8B),
        "darkgoldenrod" => rgb(0xB8860B),
        "darkgray" | "darkgrey" => rgb(0xA9A9A9),
        "darkgreen" => rgb(0x006400),
        "darkkhaki" => rgb(0xBDB76B),
        "darkmagenta" => rgb(0x8B008B),
        "darkolivegreen" => rgb(0x556B2F),
        "darkorange" => rgb(0xFF8C00),
        "darkorchid" => rgb(0x9932CC),
        "darkred" => rgb(0x8B0000),
        "darksalmon" => rgb(0xE9967A),
        "darkseagreen" => rgb(0x8FBC8F),
        "darkslateblue" => rgb(0x483D8B),
        "darkslategray" | "darkslategrey" => rgb(0x2F4F4F),
        "darkturquoise" => rgb(0x00CED1),
        "darkviolet" => rgb(0x9400D3),
        "deeppink" => rgb(0xFF1493),
        "deepskyblue" => rgb(0x00BFFF),
        "dimgray" | "dimgrey" => rgb(0x696969),
        "dodgerblue" => rgb(0x1E90FF),
        "firebrick" => rgb(0xB22222),
        "floralwhite" => rgb(0xFFFAF0),
        "forestgreen" => rgb(0x228B22),
        "fuchsia" | "magenta" => rgb(0xFF00FF),
        "gainsboro" => rgb(0xDCDCDC),
        "ghostwhite" => rgb(0xF8F8FF),
        "gold" => rgb(0xFFD700),
        "goldenrod" => rgb(0xDAA520),
        "gray" | "grey" => rgb(0x808080),
        "green" => rgb(0x008000),
        "greenyellow" => rgb(0xADFF2F),
        "honeydew" => rgb(0xF0FFF0),
        "hotpink" => rgb(0xFF69B4),
        "indianred" => rgb(0xCD5C5C),
        "indigo" => rgb(0x4B0082),
        "ivory" => rgb(0xFFFFF0),
        "khaki" => rgb(0xF0E68C),
        "lavender" => rgb(0xE6E6FA),
        "lavenderblush" => rgb(0xFFF0F5),
        "lawngreen" => rgb(0x7CFC00),
        "lemonchiffon" => rgb(0xFFFACD),
        "lightblue" => rgb(0xADD8E6),
        "lightcoral" => rgb(0xF08080),
        "lightcyan" => rgb(0xE0FFFF),
        "lightgoldenrodyellow" => rgb(0xFAFAD2),
        "lightgray" | "lightgrey" => rgb(0xD3D3D3),
        "lightgreen" => rgb(0x90EE90),
        "lightpink" => rgb(0xFFB6C1),
        "lightsalmon" => rgb(0xFFA07A),
        "lightseagreen" => rgb(0x20B2AA),
        "lightskyblue" => rgb(0x87CEFA),
        "lightslategray" | "lightslategrey" => rgb(0x778899),
        "lightsteelblue" => rgb(0xB0C4DE),
        "lightyellow" => rgb(0xFFFFE0),
        "lime" => rgb(0x00FF00),
        "limegreen" => rgb(0x32CD32),
        "linen" => rgb(0xFAF0E6),
        "maroon" => rgb(0x800000),
        "mediumaquamarine" => rgb(0x66CDAA),
        "mediumblue" => rgb(0x0000CD),
        "mediumorchid" => rgb(0xBA55D3),
        "mediumpurple" => rgb(0x9370DB),
        "mediumseagreen" => rgb(0x3CB371),
        "mediumslateblue" => rgb(0x7B68EE),
        "mediumspringgreen" => rgb(0x00FA9A),
        "mediumturquoise" => rgb(0x48D1CC),
        "mediumvioletred" => rgb(0xC71585),
        "midnightblue" => rgb(0x191970),
        "mintcream" => rgb(0xF5FFFA),
        "mistyrose" => rgb(0xFFE4E1),
        "moccasin" => rgb(0xFFE4B5),
        "navajowhite" => rgb(0xFFDEAD),
        "navy" => rgb(0x000080),
        "oldlace" => rgb(0xFDF5E6),
        "olive" => rgb(0x808000),
        "olivedrab" => rgb(0x6B8E23),
        "orange" => rgb(0xFFA500),
        "orangered" => rgb(0xFF4500),
        "orchid" => rgb(0xDA70D6),
        "palegoldenrod" => rgb(0xEEE8AA),
        "palegreen" => rgb(0x98FB98),
        "paleturquoise" => rgb(0xAFEEEE),
        "palevioletred" => rgb(0xDB7093),
        "papayawhip" => rgb(0xFFEFD5),
        "peachpuff" => rgb(0xFFDAB9),
        "peru" => rgb(0xCD853F),
        "pink" => rgb(0xFFC0CB),
        "plum" => rgb(0xDDA0DD),
        "powderblue" => rgb(0xB0E0E6),
        "purple" => rgb(0x800080),
        "rebeccapurple" => rgb(0x663399),
        "red" => rgb(0xFF0000),
        "rosybrown" => rgb(0xBC8F8F),
        "royalblue" => rgb(0x4169E1),
        "saddlebrown" => rgb(0x8B4513),
        "salmon" => rgb(0xFA8072),
        "sandybrown" => rgb(0xF4A460),
        "seagreen" => rgb(0x2E8B57),
        "seashell" => rgb(0xFFF5EE),
        "sienna" => rgb(0xA0522D),
        "silver" => rgb(0xC0C0C0),
        "skyblue" => rgb(0x87CEEB),
        "slateblue" => rgb(0x6A5ACD),
        "slategray" | "slategrey" => rgb(0x708090),
        "snow" => rgb(0xFFFAFA),
        "springgreen" => rgb(0x00FF7F),
        "steelblue" => rgb(0x4682B4),
        "tan" => rgb(0xD2B48C),
        "teal" => rgb(0x008080),
        "thistle" => rgb(0xD8BFD8),
        "tomato" => rgb(0xFF6347),
        "turquoise" => rgb(0x40E0D0),
        "violet" => rgb(0xEE82EE),
        "wheat" => rgb(0xF5DEB3),
        "white" => rgb(0xFFFFFF),
        "whitesmoke" => rgb(0xF5F5F5),
        "yellow" => rgb(0xFFFF00),
        "yellowgreen" => rgb(0x9ACD32),
        _ => return None,
    })
}

/// Parse a `border`/`border-<side>` value: a width (`0`, `4px`, or `none`),
/// optional style keywords and an optional colour. Returns the width and the
/// colour when the value names a width or `none`.
fn parse_border_style(value: &str) -> Option<BorderStyle> {
    match value.trim().to_ascii_lowercase().as_str() {
        "solid" => Some(BorderStyle::Solid),
        "dashed" => Some(BorderStyle::Dashed),
        "dotted" => Some(BorderStyle::Dotted),
        "none" | "hidden" => Some(BorderStyle::None),
        _ => None,
    }
}

fn parse_border(value: &str) -> Option<(i32, Option<Color>, Option<BorderStyle>)> {
    let mut width: Option<i32> = None;
    let mut color: Option<Color> = None;
    let mut border_style: Option<BorderStyle> = None;
    for token in value.split_whitespace() {
        let lower = token.to_ascii_lowercase();
        if lower == "none" || lower == "hidden" {
            width = Some(0);
            border_style = Some(BorderStyle::None);
        } else if let Some(px) = parse_length(token) {
            width = Some(px.max(0));
        } else if let Some(parsed) = parse_color(token) {
            color = Some(parsed);
        } else if let Some(parsed) = parse_border_style(token) {
            border_style = Some(parsed);
        }
    }
    Some((width?, color, border_style))
}

/// Parse an `outline` shorthand. Unlike `border`, a bare style keeps the
/// default medium width instead of failing.
fn parse_outline(value: &str) -> Option<(i32, Option<Color>, Option<BorderStyle>)> {
    let mut width: Option<i32> = None;
    let mut color: Option<Color> = None;
    let mut outline_style: Option<BorderStyle> = None;
    for token in value.split_whitespace() {
        let lower = token.to_ascii_lowercase();
        if lower == "none" || lower == "hidden" {
            width = Some(0);
            outline_style = Some(BorderStyle::None);
        } else if let Some(px) = parse_length(token) {
            width = Some(px.max(0));
        } else if let Some(parsed) = parse_color(token) {
            color = Some(parsed);
        } else if let Some(parsed) = parse_border_style(token) {
            outline_style = Some(parsed);
        }
    }
    if width.is_none() && color.is_none() && outline_style.is_none() {
        return None;
    }
    Some((width.unwrap_or(0), color, outline_style))
}

/// Parse `font-size` into the 7px text scale: pixels, `em`/`rem`, a
/// percentage of the parent scale, `larger`/`smaller`, the named sizes and
/// `inherit`/`initial`.
fn parse_font_scale(value: &str, parent_scale: i32) -> Option<i32> {
    let parent_scale = parent_scale.max(1);
    let lower = value.trim().to_ascii_lowercase();
    match lower.as_str() {
        "inherit" => return Some(parent_scale),
        "initial" | "medium" | "xx-small" | "x-small" | "small" => return Some(1),
        "large" | "x-large" => return Some(2),
        "xx-large" | "xxx-large" => return Some(3),
        "larger" => return Some((parent_scale + 1).min(64)),
        "smaller" => return Some((parent_scale - 1).max(1)),
        _ => {}
    }
    if let Some(percent) = lower.strip_suffix('%') {
        let pct = percent.trim().parse::<f32>().ok()?;
        if !pct.is_finite() || pct <= 0.0 {
            return None;
        }
        return Some(
            ((parent_scale as f32) * pct / 100.0)
                .round()
                .clamp(1.0, 64.0) as i32,
        );
    }
    if let Some(em) = lower.strip_suffix("rem") {
        let factor = em.trim().parse::<f32>().ok()?;
        if !factor.is_finite() || factor <= 0.0 {
            return None;
        }
        // The root text scale is 1.
        return Some(factor.round().clamp(1.0, 64.0) as i32);
    }
    if let Some(em) = lower.strip_suffix("em") {
        let factor = em.trim().parse::<f32>().ok()?;
        if !factor.is_finite() || factor <= 0.0 {
            return None;
        }
        return Some(
            ((parent_scale as f32) * factor)
                .round()
                .clamp(1.0, 64.0) as i32,
        );
    }
    parse_length(value).map(|px| (px / GLYPH_HEIGHT).max(1))
}

/// Parse an `overflow` value into its clip/scroll mode.
fn parse_overflow(value: &str) -> Option<Overflow> {
    match value.trim().to_ascii_lowercase().as_str() {
        "visible" => Some(Overflow::Visible),
        "hidden" => Some(Overflow::Hidden),
        "clip" => Some(Overflow::Clip),
        "scroll" => Some(Overflow::Scroll),
        "auto" => Some(Overflow::Auto),
        _ => None,
    }
}

/// Parse one `border-radius` token into `(pixels, percent)`: a pixel length
/// sets `percent = -1`, a percentage sets `pixels = 0`. A `calc()` over pixels
/// (how the house theme scales `--jawnos-corner`) resolves to pixels, and a
/// calc over a percentage keeps the percentage; an em/rem or mixed token this
/// engine cannot represent is still dropped.
fn parse_radius_token(token: &str) -> Option<(i32, i32)> {
    let token = token.trim();
    if let Some(percent) = token.strip_suffix('%') {
        let pct = percent.trim().parse::<f64>().ok()?;
        if !pct.is_finite() || pct < 0.0 {
            return None;
        }
        return Some((0, pct.round().clamp(0.0, 100.0) as i32));
    }
    if let Some(px) = parse_length(token) {
        return Some((px.max(0), -1));
    }
    match parse_length_unit(token)? {
        Length::Px(px) => Some((px.max(0), -1)),
        Length::Percent(percent) => Some((0, percent.clamp(0, 100))),
        Length::Calc { px, percent } if percent == 0 => Some((px.max(0), -1)),
        Length::Calc { px, percent } if px == 0 => Some((0, percent.clamp(0, 100))),
        Length::CalcEm {
            px,
            percent,
            em,
            rem,
        } if percent == 0 && em == 0 && rem == 0 => Some((px.max(0), -1)),
        _ => None,
    }
}

/// Expand 1–4 per-corner values into `[top-left, top-right, bottom-right, bottom-left]`.
fn expand_radius<T: Copy>(values: &[T]) -> Option<[T; 4]> {
    match values {
        [all] => Some([*all; 4]),
        [a, b] => Some([*a, *b, *a, *b]),
        [a, b, c] => Some([*a, *b, *c, *b]),
        [tl, tr, br, bl] => Some([*tl, *tr, *br, *bl]),
        _ => None,
    }
}

/// Parse `border-radius` values (1–4 lengths or percentages) into
/// `(pixels, percents)` per corner. Percent corners carry `pixels = 0` and a
/// `0..=100` percent; pixel corners carry `percents = -1`.
fn parse_border_radius(value: &str) -> Option<([i32; 4], [i32; 4])> {
    let mut px = Vec::new();
    let mut pct = Vec::new();
    for token in split_css_top_level(value, &[' ', '\t', '\n', '\r']) {
        let token = token.trim();
        if token.is_empty() {
            continue;
        }
        let (p, pc) = parse_radius_token(token)?;
        px.push(p);
        pct.push(pc);
    }
    Some((expand_radius(&px)?, expand_radius(&pct)?))
}

/// Parse `align-items` / a `place-*` first component.
fn parse_align_items(value: &str) -> Option<AlignItems> {
    match value.trim().to_ascii_lowercase().as_str() {
        "stretch" | "normal" => Some(AlignItems::Stretch),
        "flex-start" | "start" | "left" | "top" => Some(AlignItems::FlexStart),
        "flex-end" | "end" | "right" | "bottom" => Some(AlignItems::FlexEnd),
        "center" => Some(AlignItems::Center),
        _ => None,
    }
}

/// Parse `align-self` / a `place-self` first component; `auto` is `Some(None)`.
fn parse_align_self(value: &str) -> Option<Option<AlignItems>> {
    if value.trim().eq_ignore_ascii_case("auto") {
        return Some(None);
    }
    parse_align_items(value).map(Some)
}

/// Parse `justify-items` / a `place-*` second component.
fn parse_justify_items(value: &str) -> Option<JustifyItems> {
    match value.trim().to_ascii_lowercase().as_str() {
        "start" | "flex-start" | "left" => Some(JustifyItems::Start),
        "end" | "flex-end" | "right" => Some(JustifyItems::End),
        "center" => Some(JustifyItems::Center),
        "stretch" | "normal" => Some(JustifyItems::Stretch),
        _ => None,
    }
}

/// Parse `justify-self`; `auto` is `Some(None)`.
fn parse_justify_self(value: &str) -> Option<Option<JustifyItems>> {
    if value.trim().eq_ignore_ascii_case("auto") {
        return Some(None);
    }
    parse_justify_items(value).map(Some)
}

/// Parse `aspect-ratio`: `auto`, a positive number (`1.5` or `2`) or
/// `w / h` (optionally prefixed by `auto`). `Some(None)` is `auto`.
fn parse_aspect_ratio(value: &str) -> Option<Option<(i32, i32)>> {
    let lower = value.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return None;
    }
    if lower == "auto" {
        return Some(None);
    }
    let rest = lower.strip_prefix("auto").unwrap_or(&lower).trim();
    if rest.is_empty() {
        return Some(None);
    }
    let number = |text: &str| -> Option<i32> {
        let parsed = text.trim().parse::<f32>().ok()?;
        if !parsed.is_finite() || parsed <= 0.0 {
            return None;
        }
        Some((parsed * 1000.0).round().clamp(1.0, 1_000_000_000.0) as i32)
    };
    if let Some((width, height)) = rest.split_once('/') {
        let width = number(width)?;
        let height = number(height)?;
        return Some(Some((width, height)));
    }
    let factor = number(rest)?;
    if factor % 1000 == 0 {
        return Some(Some((factor / 1000, 1)));
    }
    Some(Some((factor, 1000)))
}

fn parse_text_decoration(value: &str) -> TextDecoration {
    let mut decoration = TextDecoration::default();
    for token in value.split_whitespace() {
        let lower = token.to_ascii_lowercase();
        if lower == "none" {
            return TextDecoration::default();
        }
        if let Some(kind) = parse_text_decoration_style(&lower) {
            decoration.style = kind;
            continue;
        }
        if let Some(color) = parse_color(token) {
            decoration.color = Some(color);
            continue;
        }
        match lower.as_str() {
            "underline" => decoration.underline = true,
            "line-through" => decoration.line_through = true,
            "overline" => decoration.overline = true,
            _ => {}
        }
    }
    decoration
}

fn parse_text_decoration_style(value: &str) -> Option<TextDecorationStyle> {
    match value.trim().to_ascii_lowercase().as_str() {
        "solid" => Some(TextDecorationStyle::Solid),
        "double" => Some(TextDecorationStyle::Double),
        "dotted" => Some(TextDecorationStyle::Dotted),
        "dashed" => Some(TextDecorationStyle::Dashed),
        _ => None,
    }
}

fn apply_border_side(
    side: &mut i32,
    border_color: &mut Option<Color>,
    border_style: &mut BorderStyle,
    value: &str,
) {
    if let Some((width, color, style)) = parse_border(value) {
        *side = width;
        if color.is_some() {
            *border_color = color;
        }
        if let Some(style) = style {
            *border_style = style;
        }
    }
}

/// Parse a CSS length in pixels (`0`, `12px`, `-2px`), a percentage of the
/// containing block (`50%`), `em`/`rem` units, `calc()` or `min()`/`max()`/
/// `clamp()` over linear arguments; other units are ignored.
pub fn parse_length_unit(value: &str) -> Option<Length> {
    let value = value.trim();
    let lower = value.to_ascii_lowercase();
    if lower.starts_with("calc(") && value.ends_with(')') {
        return parse_calc_length(value);
    }
    for name in ["min(", "max(", "clamp("] {
        if lower.starts_with(name) && value.ends_with(')') {
            return parse_length_function(
                &lower[..name.len() - 1],
                &value[name.len()..value.len() - 1],
            );
        }
    }
    if lower.ends_with("rem") && lower.len() > 3 {
        if let Ok(factor) = value[..value.len() - 3].parse::<f64>() {
            if factor.is_finite() {
                return Some(Length::Rem((factor * 100.0).round() as i32));
            }
        }
        return None;
    }
    if lower.ends_with("em") && lower.len() > 2 {
        if let Ok(factor) = value[..value.len() - 2].parse::<f64>() {
            if factor.is_finite() {
                return Some(Length::Em((factor * 100.0).round() as i32));
            }
        }
        return None;
    }
    if let Some(percent) = value.strip_suffix('%') {
        let digits = percent.trim_start_matches('-');
        if !digits.is_empty() && digits.bytes().all(|byte| byte.is_ascii_digit()) {
            return percent.parse::<i32>().ok().map(|pct| Length::Percent(pct.max(0)));
        }
        return None;
    }
    parse_length(value).map(|px| Length::Px(px.max(0)))
}

/// Parse an inset offset (`top`/`right`/`bottom`/`left`) as a signed length.
/// The dock tucks by setting a negative `bottom`/`top`/`left`/`right`, which
/// `parse_length_unit` deliberately clamps to zero for box sizes.
pub fn parse_offset_length(value: &str) -> Option<Length> {
    let value = value.trim();
    let lower = value.to_ascii_lowercase();
    if lower.starts_with("calc(") && value.ends_with(')') {
        return parse_calc_length(value);
    }
    for name in ["min(", "max(", "clamp("] {
        if lower.starts_with(name) && value.ends_with(')') {
            return parse_length_function(
                &lower[..name.len() - 1],
                &value[name.len()..value.len() - 1],
            );
        }
    }
    if lower.ends_with("rem") && lower.len() > 3 {
        if let Ok(factor) = value[..value.len() - 3].parse::<f64>() {
            if factor.is_finite() {
                return Some(Length::Rem((factor * 100.0).round() as i32));
            }
        }
        return None;
    }
    if lower.ends_with("em") && lower.len() > 2 {
        if let Ok(factor) = value[..value.len() - 2].parse::<f64>() {
            if factor.is_finite() {
                return Some(Length::Em((factor * 100.0).round() as i32));
            }
        }
        return None;
    }
    if let Some(percent) = value.strip_suffix('%') {
        // Fractional percentages (`12.5%`) round to the whole-percent
        // granularity Length::Percent carries (job 00000491).
        return percent
            .trim()
            .parse::<f64>()
            .ok()
            .filter(|pct| pct.is_finite())
            .map(|pct| Length::Percent(pct.round() as i32));
    }
    if lower.ends_with("px") && lower.len() > 2 {
        if let Ok(px) = value[..value.len() - 2].trim().parse::<f64>() {
            if px.is_finite() {
                return Some(Length::Px(px.round() as i32));
            }
        }
        return None;
    }
    parse_length(value).map(Length::Px)
}

/// Parse a CSS length in pixels (`0`, `12px`, `-2px`); other units are ignored.
pub fn parse_length(value: &str) -> Option<i32> {
    let value = value.trim();
    if value == "0" {
        return Some(0);
    }
    let digits = value.strip_suffix("px").unwrap_or(value);
    if !digits
        .trim_start_matches('-')
        .bytes()
        .all(|byte| byte.is_ascii_digit())
    {
        return None;
    }
    digits.parse::<i32>().ok()
}

#[derive(Clone, Copy)]
enum CalcValue {
    Number(f64),
    Length {
        px: f64,
        pct: f64,
        em: f64,
        rem: f64,
    },
    /// An angle in degrees.
    Angle(f64),
}

impl CalcValue {
    fn add(self, other: CalcValue, sign: f64) -> Option<CalcValue> {
        match (self, other) {
            (CalcValue::Number(a), CalcValue::Number(b)) => Some(CalcValue::Number(a + sign * b)),
            (CalcValue::Angle(a), CalcValue::Angle(b)) => {
                Some(CalcValue::Angle(a + sign * b))
            }
            (
                CalcValue::Length {
                    px: apx,
                    pct: apct,
                    em: aem,
                    rem: arem,
                },
                CalcValue::Length {
                    px: bpx,
                    pct: bpct,
                    em: bem,
                    rem: brem,
                },
            ) => Some(CalcValue::Length {
                px: apx + sign * bpx,
                pct: apct + sign * bpct,
                em: aem + sign * bem,
                rem: arem + sign * brem,
            }),
            _ => None,
        }
    }

    fn multiply(self, other: CalcValue) -> Option<CalcValue> {
        match (self, other) {
            (CalcValue::Number(a), CalcValue::Number(b)) => Some(CalcValue::Number(a * b)),
            (CalcValue::Angle(a), CalcValue::Number(b))
            | (CalcValue::Number(b), CalcValue::Angle(a)) => Some(CalcValue::Angle(a * b)),
            (CalcValue::Number(a), CalcValue::Length { px, pct, em, rem })
            | (CalcValue::Length { px, pct, em, rem }, CalcValue::Number(a)) => {
                Some(CalcValue::Length {
                    px: px * a,
                    pct: pct * a,
                    em: em * a,
                    rem: rem * a,
                })
            }
            _ => None,
        }
    }

    fn divide(self, other: CalcValue) -> Option<CalcValue> {
        match (self, other) {
            (CalcValue::Number(a), CalcValue::Number(b)) if b != 0.0 => {
                Some(CalcValue::Number(a / b))
            }
            (CalcValue::Angle(a), CalcValue::Number(b)) if b != 0.0 => {
                Some(CalcValue::Angle(a / b))
            }
            (CalcValue::Length { px, pct, em, rem }, CalcValue::Number(b)) if b != 0.0 => {
                Some(CalcValue::Length {
                    px: px / b,
                    pct: pct / b,
                    em: em / b,
                    rem: rem / b,
                })
            }
            _ => None,
        }
    }

    fn is_finite(self) -> bool {
        match self {
            CalcValue::Number(value) => value.is_finite(),
            CalcValue::Angle(value) => value.is_finite(),
            CalcValue::Length { px, pct, em, rem } => {
                px.is_finite() && pct.is_finite() && em.is_finite() && rem.is_finite()
            }
        }
    }
}

struct CalcParser<'a> {
    bytes: &'a [u8],
    pos: usize,
    depth: usize,
}

impl<'a> CalcParser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() && self.bytes[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn peek(&mut self) -> Option<u8> {
        self.skip_ws();
        self.bytes.get(self.pos).copied()
    }

    fn expression(&mut self) -> Option<CalcValue> {
        let mut left = self.term()?;
        loop {
            match self.peek() {
                Some(b'+') => {
                    self.pos += 1;
                    let right = self.term()?;
                    left = left.add(right, 1.0)?;
                }
                Some(b'-') => {
                    self.pos += 1;
                    let right = self.term()?;
                    left = left.add(right, -1.0)?;
                }
                _ => break,
            }
            if !left.is_finite() {
                return None;
            }
        }
        Some(left)
    }

    fn term(&mut self) -> Option<CalcValue> {
        let mut left = self.factor()?;
        loop {
            match self.peek() {
                Some(b'*') => {
                    self.pos += 1;
                    let right = self.factor()?;
                    left = left.multiply(right)?;
                }
                Some(b'/') => {
                    self.pos += 1;
                    let right = self.factor()?;
                    left = left.divide(right)?;
                }
                _ => break,
            }
            if !left.is_finite() {
                return None;
            }
        }
        Some(left)
    }

    fn factor(&mut self) -> Option<CalcValue> {
        match self.peek()? {
            b'(' => {
                // Page CSS must not overflow the host stack with deeply
                // nested parentheses; legitimate calc() nests a few levels.
                if self.depth >= 64 {
                    return None;
                }
                self.depth += 1;
                self.pos += 1;
                let value = self.expression();
                self.depth -= 1;
                let value = value?;
                if self.peek()? != b')' {
                    return None;
                }
                self.pos += 1;
                Some(value)
            }
            _ => self.number_or_length(),
        }
    }

    fn number_or_length(&mut self) -> Option<CalcValue> {
        self.skip_ws();
        let start = self.pos;
        if matches!(self.bytes.get(self.pos), Some(b'+') | Some(b'-')) {
            self.pos += 1;
        }
        let digits_start = self.pos;
        while self.pos < self.bytes.len()
            && (self.bytes[self.pos].is_ascii_digit() || self.bytes[self.pos] == b'.')
        {
            self.pos += 1;
        }
        if self.pos == digits_start {
            return None;
        }
        let number: f64 = std::str::from_utf8(&self.bytes[start..self.pos])
            .ok()?
            .parse()
            .ok()?;
        if !number.is_finite() {
            return None;
        }
        let unit_start = self.pos;
        while self.pos < self.bytes.len()
            && (self.bytes[self.pos].is_ascii_alphabetic() || self.bytes[self.pos] == b'%')
        {
            self.pos += 1;
        }
        let unit = std::str::from_utf8(&self.bytes[unit_start..self.pos])
            .ok()?
            .to_ascii_lowercase();
        match unit.as_str() {
            "" => Some(CalcValue::Number(number)),
            "px" => Some(CalcValue::Length {
                px: number,
                pct: 0.0,
                em: 0.0,
                rem: 0.0,
            }),
            "%" => Some(CalcValue::Length {
                px: 0.0,
                pct: number,
                em: 0.0,
                rem: 0.0,
            }),
            "em" => Some(CalcValue::Length {
                px: 0.0,
                pct: 0.0,
                em: number,
                rem: 0.0,
            }),
            "rem" => Some(CalcValue::Length {
                px: 0.0,
                pct: 0.0,
                em: 0.0,
                rem: number,
            }),
            "deg" => Some(CalcValue::Angle(number)),
            "rad" => Some(CalcValue::Angle(number.to_degrees())),
            "turn" => Some(CalcValue::Angle(number * 360.0)),
            "grad" => Some(CalcValue::Angle(number * 0.9)),
            _ => None,
        }
    }
}

fn parse_calc_length(value: &str) -> Option<Length> {
    let trimmed = value.trim();
    if !trimmed.to_ascii_lowercase().starts_with("calc(") || !trimmed.ends_with(')') {
        return None;
    }
    let inner = &trimmed[5..trimmed.len() - 1];
    let result = eval_calc_expression(inner)?;
    calc_value_to_length(result)
}

fn eval_calc_expression(text: &str) -> Option<CalcValue> {
    let mut parser = CalcParser {
        bytes: text.as_bytes(),
        pos: 0,
        depth: 0,
    };
    let result = parser.expression()?;
    parser.skip_ws();
    if parser.pos != parser.bytes.len() || !result.is_finite() {
        return None;
    }
    Some(result)
}

fn calc_value_to_length(result: CalcValue) -> Option<Length> {
    let (px, percent, em, rem) = match result {
        CalcValue::Length { px, pct, em, rem } => (
            px.round() as i32,
            pct.round() as i32,
            (em * 100.0).round() as i32,
            (rem * 100.0).round() as i32,
        ),
        CalcValue::Number(number) if number == 0.0 => (0, 0, 0, 0),
        CalcValue::Number(_) | CalcValue::Angle(_) => return None,
    };
    if em == 0 && rem == 0 {
        Some(Length::Calc { px, percent })
    } else {
        Some(Length::CalcEm {
            px,
            percent,
            em,
            rem,
        })
    }
}

fn split_calc_arguments(text: &str) -> Option<Vec<&str>> {
    let bytes = text.as_bytes();
    let mut depth = 0i32;
    let mut start = 0usize;
    let mut parts = Vec::new();
    for (index, &byte) in bytes.iter().enumerate() {
        match byte {
            b'(' => depth += 1,
            b')' => {
                depth -= 1;
                if depth < 0 {
                    return None;
                }
            }
            b',' if depth == 0 => {
                let part = text[start..index].trim();
                if part.is_empty() {
                    return None;
                }
                parts.push(part);
                start = index + 1;
            }
            _ => {}
        }
    }
    if depth != 0 {
        return None;
    }
    let part = text[start..].trim();
    if part.is_empty() {
        return None;
    }
    parts.push(part);
    Some(parts)
}

fn calc_value_to_linear(value: CalcValue) -> Option<LinearLength> {
    match value {
        CalcValue::Length { px, pct, em, rem } => Some(LinearLength {
            px: px.round() as i32,
            percent: pct.round() as i32,
            em: (em * 100.0).round() as i32,
            rem: (rem * 100.0).round() as i32,
        }),
        CalcValue::Number(number) if number == 0.0 => Some(LinearLength::default()),
        CalcValue::Number(_) | CalcValue::Angle(_) => None,
    }
}

fn parse_length_function(name: &str, inner: &str) -> Option<Length> {
    let args = split_calc_arguments(inner)?;
    let mut values = Vec::new();
    for arg in args {
        values.push(calc_value_to_linear(eval_calc_expression(arg)?)?);
    }
    match (name, values.as_slice()) {
        ("min", [a, b]) => Some(Length::Min(*a, *b)),
        ("max", [a, b]) => Some(Length::Max(*a, *b)),
        ("clamp", [a, b, c]) => Some(Length::Clamp(*a, *b, *c)),
        _ => None,
    }
}

fn resolve_linear_px(linear: LinearLength, font_scale: i32, root_scale: i32) -> i32 {
    linear.px
        + ((linear.em as i64 * font_scale as i64 * 7) / 100) as i32
        + ((linear.rem as i64 * root_scale as i64 * 7) / 100) as i32
}

fn fold_linear_range(
    kind: u8,
    a: LinearLength,
    b: LinearLength,
    c: Option<LinearLength>,
    font_scale: i32,
    root_scale: i32,
) -> Option<(i32, i32)> {
    if [Some(a), Some(b), c]
        .iter()
        .flatten()
        .all(|arg| arg.percent == 0)
    {
        let va = resolve_linear_px(a, font_scale, root_scale);
        let vb = resolve_linear_px(b, font_scale, root_scale);
        let value = match kind {
            0 => va.min(vb),
            1 => va.max(vb),
            _ => {
                let high = resolve_linear_px(c.unwrap_or(b), font_scale, root_scale);
                vb.max(va).min(high)
            }
        };
        return Some((value, 0));
    }
    if [Some(a), Some(b), c]
        .iter()
        .flatten()
        .all(|arg| arg.px == 0 && arg.em == 0 && arg.rem == 0)
    {
        let va = a.percent;
        let vb = b.percent;
        let value = match kind {
            0 => va.min(vb),
            1 => va.max(vb),
            _ => vb.max(va).min(c.unwrap_or(b).percent),
        };
        return Some((0, value));
    }
    None
}

fn length_parts(length: Length, font_scale: i32, root_scale: i32) -> Option<(i32, i32)> {
    match length {
        Length::Px(px) => Some((px, 0)),
        Length::Percent(pct) => Some((0, pct)),
        Length::Calc { px, percent } => Some((px, percent)),
        Length::CalcEm { px, percent, em, rem } => Some((
            px + ((em as i64 * font_scale as i64 * 7) / 100) as i32
                + ((rem as i64 * root_scale as i64 * 7) / 100) as i32,
            percent,
        )),
        Length::Em(value) => Some((((value as i64 * font_scale as i64 * 7) / 100) as i32, 0)),
        Length::Rem(value) => Some((((value as i64 * root_scale as i64 * 7) / 100) as i32, 0)),
        Length::Min(a, b) => fold_linear_range(0, a, b, None, font_scale, root_scale),
        Length::Max(a, b) => fold_linear_range(1, a, b, None, font_scale, root_scale),
        Length::Clamp(a, b, c) => fold_linear_range(2, a, b, Some(c), font_scale, root_scale),
    }
}

fn finalize_linear(linear: LinearLength, font_scale: i32, root_scale: i32) -> LinearLength {
    LinearLength {
        px: resolve_linear_px(linear, font_scale, root_scale),
        percent: linear.percent,
        em: 0,
        rem: 0,
    }
}

fn finalize_length(length: Length, font_scale: i32, root_scale: i32) -> Length {
    match length {
        Length::Em(value) => Length::Px(((value as i64 * font_scale as i64 * 7) / 100) as i32),
        Length::Rem(value) => Length::Px(((value as i64 * root_scale as i64 * 7) / 100) as i32),
        Length::CalcEm { px, percent, em, rem } => Length::Calc {
            px: px
                + ((em as i64 * font_scale as i64 * 7) / 100) as i32
                + ((rem as i64 * root_scale as i64 * 7) / 100) as i32,
            percent,
        },
        Length::Min(a, b) => Length::Min(
            finalize_linear(a, font_scale, root_scale),
            finalize_linear(b, font_scale, root_scale),
        ),
        Length::Max(a, b) => Length::Max(
            finalize_linear(a, font_scale, root_scale),
            finalize_linear(b, font_scale, root_scale),
        ),
        Length::Clamp(a, b, c) => Length::Clamp(
            finalize_linear(a, font_scale, root_scale),
            finalize_linear(b, font_scale, root_scale),
            finalize_linear(c, font_scale, root_scale),
        ),
        other => other,
    }
}

/// Parse a `margin` shorthand; `auto` sides become 0 and the horizontal
/// centring flags are set for `left`/`right`.
fn parse_margin(
    value: &str,
    font_scale: i32,
    root_scale: i32,
) -> Option<(Edges, Edges, bool, bool)> {
    let tokens: Vec<&str> = split_length_tokens(value);
    let is_auto = |token: &str| token.eq_ignore_ascii_case("auto");
    let units: Vec<Length> = tokens
        .iter()
        .map(|token| {
            if is_auto(token) {
                Some(Length::Px(0))
            } else {
                parse_length_unit(token)
            }
        })
        .collect::<Option<Vec<Length>>>()?;
    let (px, percent) = expand_edges(&units, font_scale, root_scale)?;
    let left_auto = match tokens.as_slice() {
        [all] => is_auto(all),
        [_, horizontal] => is_auto(horizontal),
        [_, horizontal, _] => is_auto(horizontal),
        [_, _, _, left] => is_auto(left),
        _ => return None,
    };
    let right_auto = match tokens.as_slice() {
        [all] => is_auto(all),
        [_, horizontal] => is_auto(horizontal),
        [_, horizontal, _] => is_auto(horizontal),
        [_, right, _, _] => is_auto(right),
        _ => return None,
    };
    Some((px, percent, left_auto, right_auto))
}

fn expand_edges(units: &[Length], font_scale: i32, root_scale: i32) -> Option<(Edges, Edges)> {
    let (top, right, bottom, left) = match units {
        [all] => (*all, *all, *all, *all),
        [vertical, horizontal] => (*vertical, *horizontal, *vertical, *horizontal),
        [top, horizontal, bottom] => (*top, *horizontal, *bottom, *horizontal),
        [top, right, bottom, left] => (*top, *right, *bottom, *left),
        _ => return None,
    };
    let mut px = [0i32; 4];
    let mut percent = [0i32; 4];
    for (index, unit) in [top, right, bottom, left].iter().enumerate() {
        let (value_px, value_percent) = length_parts(*unit, font_scale, root_scale)?;
        px[index] = value_px;
        percent[index] = value_percent;
    }
    Some((
        Edges {
            top: px[0],
            right: px[1],
            bottom: px[2],
            left: px[3],
        },
        Edges {
            top: percent[0],
            right: percent[1],
            bottom: percent[2],
            left: percent[3],
        },
    ))
}

fn split_length_tokens(value: &str) -> Vec<&str> {
    let mut tokens = Vec::new();
    let mut depth = 0i32;
    let mut start: Option<usize> = None;
    for (index, ch) in value.char_indices() {
        match ch {
            '(' => {
                depth += 1;
                if start.is_none() {
                    start = Some(index);
                }
            }
            ')' => {
                depth -= 1;
                if start.is_none() {
                    start = Some(index);
                }
            }
            c if c.is_whitespace() && depth == 0 => {
                if let Some(begin) = start.take() {
                    tokens.push(&value[begin..index]);
                }
            }
            _ => {
                if start.is_none() {
                    start = Some(index);
                }
            }
        }
    }
    if let Some(begin) = start {
        tokens.push(&value[begin..]);
    }
    tokens
}

fn parse_edges_units(value: &str, font_scale: i32, root_scale: i32) -> Option<(Edges, Edges)> {
    let units: Vec<Length> = split_length_tokens(value)
        .into_iter()
        .map(parse_length_unit)
        .collect::<Option<Vec<Length>>>()?;
    expand_edges(&units, font_scale, root_scale)
}

fn set_edge_unit(
    px: &mut i32,
    percent: &mut i32,
    value: &str,
    font_scale: i32,
    root_scale: i32,
) -> bool {
    match parse_length_unit(value).and_then(|length| length_parts(length, font_scale, root_scale)) {
        Some((value_px, value_percent)) => {
            *px = value_px;
            *percent = value_percent;
            true
        }
        None => false,
    }
}

fn area_name_hash(name: &str) -> Option<u32> {
    let mut chars = name.chars();
    let first = chars.next()?;
    if !(first.is_ascii_alphabetic() || first == '_' || first == '-') {
        return None;
    }
    if !chars.all(|ch| ch.is_ascii_alphanumeric() || ch == '_' || ch == '-') {
        return None;
    }
    let mut hash: u32 = 2166136261;
    for byte in name.bytes() {
        hash ^= byte as u32;
        hash = hash.wrapping_mul(16777619);
    }
    if hash == 0 {
        hash = 1;
    }
    Some(hash)
}

fn parse_grid_area_name(value: &str) -> Option<u32> {
    let trimmed = value.trim();
    if trimmed.is_empty() || trimmed.contains('/') || trimmed.eq_ignore_ascii_case("auto") {
        return None;
    }
    area_name_hash(trimmed)
}

fn parse_grid_areas(value: &str) -> Option<GridAreas> {
    let trimmed = value.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.eq_ignore_ascii_case("none") {
        return Some(GridAreas::default());
    }
    let bytes = trimmed.as_bytes();
    let mut pos = 0usize;
    let mut rows: Vec<Vec<u32>> = Vec::new();
    let mut cols = 0usize;
    while pos < bytes.len() {
        while pos < bytes.len() && bytes[pos].is_ascii_whitespace() {
            pos += 1;
        }
        if pos >= bytes.len() {
            break;
        }
        let quote = bytes[pos];
        if quote != b'"' && quote != b'\'' {
            return None;
        }
        pos += 1;
        let start = pos;
        while pos < bytes.len() && bytes[pos] != quote {
            pos += 1;
        }
        if pos >= bytes.len() {
            return None;
        }
        let row_text = &trimmed[start..pos];
        pos += 1;
        let mut row: Vec<u32> = Vec::new();
        for token in row_text.split_whitespace() {
            let hash = if token.chars().all(|ch| ch == '.') {
                0
            } else {
                area_name_hash(token)?
            };
            row.push(hash);
        }
        if row.is_empty() {
            return None;
        }
        if rows.is_empty() {
            cols = row.len();
            if cols > MAX_GRID_TRACKS {
                return None;
            }
        } else if row.len() != cols {
            return None;
        }
        if rows.len() >= MAX_GRID_TRACKS {
            return None;
        }
        rows.push(row);
    }
    if rows.is_empty() {
        return None;
    }
    let mut names: Vec<u32> = rows
        .iter()
        .flatten()
        .copied()
        .filter(|&hash| hash != 0)
        .collect();
    names.sort_unstable();
    names.dedup();
    for name in names {
        let mut min_r = usize::MAX;
        let mut max_r = 0usize;
        let mut min_c = usize::MAX;
        let mut max_c = 0usize;
        for (row, cells) in rows.iter().enumerate() {
            for (col, &cell) in cells.iter().enumerate() {
                if cell == name {
                    min_r = min_r.min(row);
                    max_r = max_r.max(row);
                    min_c = min_c.min(col);
                    max_c = max_c.max(col);
                }
            }
        }
        for row in min_r..=max_r {
            for col in min_c..=max_c {
                if rows[row][col] != name {
                    return None;
                }
            }
        }
    }
    let mut areas = GridAreas::default();
    areas.rows = rows.len() as u8;
    areas.cols = cols as u8;
    for (row, cells) in rows.iter().enumerate() {
        for (col, &hash) in cells.iter().enumerate() {
            areas.cells[row * MAX_GRID_TRACKS + col] = hash;
        }
    }
    Some(areas)
}

fn parse_edges(value: &str) -> Option<Edges> {
    let values: Vec<i32> = value
        .split_whitespace()
        .map(parse_length)
        .collect::<Option<Vec<i32>>>()?;
    match values.as_slice() {
        [all] => Some(Edges {
            top: *all,
            right: *all,
            bottom: *all,
            left: *all,
        }),
        [vertical, horizontal] => Some(Edges {
            top: *vertical,
            right: *horizontal,
            bottom: *vertical,
            left: *horizontal,
        }),
        [top, horizontal, bottom] => Some(Edges {
            top: *top,
            right: *horizontal,
            bottom: *bottom,
            left: *horizontal,
        }),
        [top, right, bottom, left] => Some(Edges {
            top: *top,
            right: *right,
            bottom: *bottom,
            left: *left,
        }),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::css::StyleSheet;
    use jawn_web_text::html::Element;

    fn el(tag: &str, attrs: &[(&str, &str)]) -> Element {
        let mut element = Element::new(tag);
        element.attrs = attrs
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        element
    }

    #[test]
    fn parses_hex_named_and_rgb_colors() {
        assert_eq!(parse_color("#f00"), Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(parse_color("#112233"), Some(Color::rgba(0x11, 0x22, 0x33, 255)));
        assert_eq!(parse_color("blue"), Some(Color::rgba(0, 0, 255, 255)));
        assert_eq!(
            parse_color("rgba(10, 20, 30, 0.5)"),
            Some(Color::rgba(10, 20, 30, 128))
        );
        assert_eq!(parse_color("nonsense"), None);
    }

    #[test]
    fn parses_hsl_and_full_named_colors() {
        assert_eq!(
            parse_color("hsl(0, 100%, 50%)"),
            Some(Color::rgba(255, 0, 0, 255))
        );
        assert_eq!(
            parse_color("hsl(120 100% 50%)"),
            Some(Color::rgba(0, 255, 0, 255))
        );
        assert_eq!(
            parse_color("hsla(240, 100%, 50%, 0.5)"),
            Some(Color::rgba(0, 0, 255, 128))
        );
        assert_eq!(
            parse_color("hsl(0.5turn 100% 50%)"),
            Some(Color::rgba(0, 255, 255, 255))
        );
        assert_eq!(
            parse_color("hsl(0, 0%, 50%)"),
            Some(Color::rgba(128, 128, 128, 255))
        );
        assert_eq!(
            parse_color("rebeccapurple"),
            Some(Color::rgba(0x66, 0x33, 0x99, 255))
        );
        assert_eq!(
            parse_color("cornflowerblue"),
            Some(Color::rgba(0x64, 0x95, 0xED, 255))
        );
        assert_eq!(
            parse_color("salmon"),
            Some(Color::rgba(250, 128, 114, 255))
        );
        assert_eq!(
            parse_color("rgb(255 0 0 / 50%)"),
            Some(Color::rgba(255, 0, 0, 128))
        );
    }

    #[test]
    fn cascade_prefers_specificity_and_inline_style() {
        let sheet = StyleSheet::parse(
            ".a { background: #ff0000; } #x { background: #00ff00; }",
        );
        let element = el("div", &[("class", "a"), ("id", "x"), ("style", "background: #0000ff")]);
        let style = compute_style(&element, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.background, Some(Color::rgba(0, 0, 255, 255)));

        let no_inline = el("div", &[("class", "a"), ("id", "x")]);
        let style = compute_style(&no_inline, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.background, Some(Color::rgba(0, 255, 0, 255)));
    }

    #[test]
    fn important_rule_beats_higher_specificity_and_inline_normal() {
        let sheet = StyleSheet::parse(
            "div { color: red !important; background: #0000ff; } \
             #x { background: #00ff00; } \
             .a { background: #ff0000 !important; }",
        );
        let element = el(
            "div",
            &[
                ("id", "x"),
                ("class", "a"),
                ("style", "color: #000000; background: #123456"),
            ],
        );
        let style = compute_style(&element, &[], &ComputedStyle::initial(), &sheet);
        // `!important` beats inline normal even with lower specificity.
        assert_eq!(style.color, Color::rgba(255, 0, 0, 255));
        // No normal declaration can beat an `!important` one.
        assert_eq!(style.background, Some(Color::rgba(255, 0, 0, 255)));

        let no_important = StyleSheet::parse(
            "#x { background: #00ff00; } .a { background: #ff0000; }",
        );
        let style = compute_style(
            &el("div", &[("id", "x"), ("class", "a")]),
            &[],
            &ComputedStyle::initial(),
            &no_important,
        );
        assert_eq!(style.background, Some(Color::rgba(0, 255, 0, 255)));
    }

    #[test]
    fn inline_important_beats_author_important() {
        let sheet = StyleSheet::parse("div { color: red !important; }") ;
        let element = el("div", &[("style", "color: #00ff00 !important")]);
        let style = compute_style(&element, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.color, Color::rgba(0, 255, 0, 255));
    }

    #[test]
    fn font_size_relative_units_keywords_and_inherit() {
        let sheet = StyleSheet::parse(
            ".em { font-size: 1.5em } .pct { font-size: 150% } .large { font-size: larger } \
             .smaller { font-size: smaller } .named { font-size: large } .inherit { font-size: inherit }",
        );
        let parent = ComputedStyle {
            font_scale: 2,
            ..ComputedStyle::initial()
        };
        let em = compute_style(&el("div", &[("class", "em")]), &[], &parent, &sheet);
        assert_eq!(em.font_scale, 3);
        let pct = compute_style(&el("div", &[("class", "pct")]), &[], &parent, &sheet);
        assert_eq!(pct.font_scale, 3);
        let large = compute_style(&el("div", &[("class", "large")]), &[], &parent, &sheet);
        assert_eq!(large.font_scale, 3);
        let smaller = compute_style(&el("div", &[("class", "smaller")]), &[], &parent, &sheet);
        assert_eq!(smaller.font_scale, 1);
        let named = compute_style(&el("div", &[("class", "named")]), &[], &parent, &sheet);
        assert_eq!(named.font_scale, 2);
        let inherit = compute_style(&el("div", &[("class", "inherit")]), &[][..], &parent, &sheet);
        assert_eq!(inherit.font_scale, 2);
        // An inline style with em also resolves against the parent scale.
        let inline = compute_style(&el("div", &[("style", "font-size: 2em")]), &[], &parent, &sheet);
        assert_eq!(inline.font_scale, 4);
        let px = compute_style(&el("div", &[("style", "font-size: 21px")]), &[], &parent, &sheet);
        assert_eq!(px.font_scale, 3);
        let zero = compute_style(&el("div", &[("style", "font-size: 1em")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(zero.font_scale, 1);
    }

    #[test]
    fn parses_justify_items_self_and_place_shorthands() {
        let sheet = StyleSheet::parse(
            ".g { justify-items: center; } \
             .a { justify-items: end; justify-self: start; } \
             .b { place-items: center end; place-self: end center; } \
             .c { justify-self: center; justify-self: auto; }",
        );
        let g = compute_style(&el("div", &[("class", "g")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(g.justify_items, JustifyItems::Center);
        assert_eq!(g.justify_self, None);
        let a = compute_style(&el("div", &[("class", "a")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(a.justify_items, JustifyItems::End);
        assert_eq!(a.justify_self, Some(JustifyItems::Start));
        let b = compute_style(&el("div", &[("class", "b")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(b.align_items, AlignItems::Center);
        assert_eq!(b.justify_items, JustifyItems::End);
        assert_eq!(b.align_self, Some(AlignItems::FlexEnd));
        assert_eq!(b.justify_self, Some(JustifyItems::Center));
        let c = compute_style(&el("div", &[("class", "c")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(c.justify_self, None, "auto resets justify-self");
        let stretched = compute_style(&el("div", &[("style", "place-items: stretch")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(stretched.align_items, AlignItems::Stretch);
        assert_eq!(stretched.justify_items, JustifyItems::Stretch);
    }

    #[test]
    fn parses_aspect_ratio_and_auto() {
        let sheet = StyleSheet::parse(
            ".a { aspect-ratio: 16 / 9 } .b { aspect-ratio: 1.5 } \
             .c { aspect-ratio: 2 } .d { aspect-ratio: 4 / 3; aspect-ratio: auto }",
        );
        let a = compute_style(&el("div", &[("class", "a")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(a.aspect_ratio, Some((16000, 9000)));
        let b = compute_style(&el("div", &[("class", "b")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(b.aspect_ratio, Some((1500, 1000)));
        let c = compute_style(&el("div", &[("class", "c")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(c.aspect_ratio, Some((2, 1)));
        let d = compute_style(&el("div", &[("class", "d")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(d.aspect_ratio, None);
        let bad = compute_style(&el("div", &[("style", "aspect-ratio: 0 / 2")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(bad.aspect_ratio, None);
    }

    #[test]
    fn parses_outline_shorthand_and_longhands() {
        let sheet = StyleSheet::parse(
            ".a { outline: 3px dashed #ff0000; outline-offset: 2px } \
             .b { outline-style: solid; outline-color: #00ff00 } \
             .c { outline: 2px solid red; outline: none }",
        );
        let a = compute_style(&el("div", &[("class", "a")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(a.outline_width, 3);
        assert_eq!(a.outline_style, BorderStyle::Dashed);
        assert_eq!(a.outline_color, Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(a.outline_offset, 2);
        let b = compute_style(&el("div", &[("class", "b")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(b.outline_width, 2, "medium default");
        assert_eq!(b.outline_style, BorderStyle::Solid);
        assert_eq!(b.outline_color, Some(Color::rgba(0, 255, 0, 255)));
        let c = compute_style(&el("div", &[("class", "c")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(c.outline_width, 0);
        assert_eq!(c.outline_style, BorderStyle::None);
    }

    #[test]
    fn inheritance_carries_color_scale_and_alignment() {
        let parent = el("div", &[("style", "color: #ff0000; font-size: 14px; text-align: center")]);
        let parent_style = compute_style(&parent, &[], &ComputedStyle::initial(), &StyleSheet::default());
        assert_eq!(parent_style.font_scale, 2);
        let child_style = ComputedStyle::for_tag("span", &parent_style);
        assert_eq!(child_style.color, Color::rgba(255, 0, 0, 255));
        assert_eq!(child_style.font_scale, 2);
        assert_eq!(child_style.text_align, TextAlign::Center);
        assert_eq!(child_style.background, None);
    }

    #[test]
    fn parses_edges_and_lengths() {
        let sheet = StyleSheet::parse("div { margin: 2px 4px 6px 8px; padding: 3px; width: 12px; height: 20px }");
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.margin, Edges { top: 2, right: 4, bottom: 6, left: 8 });
        assert_eq!(style.padding, Edges { top: 3, right: 3, bottom: 3, left: 3 });
        assert_eq!(style.width, Some(Length::Px(12)));
        assert_eq!(style.height, Some(20));
    }

    #[test]
    fn parses_percent_and_min_max_widths() {
        let sheet = StyleSheet::parse(
            "div { width: 50%; min-width: 20px; max-width: 80% }",
        );
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.width, Some(Length::Percent(50)));
        assert_eq!(style.min_width, Some(Length::Px(20)));
        assert_eq!(style.max_width, Some(Length::Percent(80)));
    }

    #[test]
    fn parses_auto_horizontal_margins() {
        let sheet = StyleSheet::parse("div { margin: 0 auto }");
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.margin, Edges::default());
        assert!(style.margin_left_auto && style.margin_right_auto);

        let sheet = StyleSheet::parse("div { margin-left: auto; margin-right: 4px }");
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert!(style.margin_left_auto);
        assert!(!style.margin_right_auto);
        assert_eq!(style.margin.right, 4);

        let sheet = StyleSheet::parse("div { margin: 0 auto; margin: 2px }");
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert!(!style.margin_left_auto && !style.margin_right_auto);
    }

    #[test]
    fn parses_percentage_margin_and_padding() {
        let sheet = StyleSheet::parse("div { margin: 10% 2px; padding: 5% } .a { padding-left: 25% }");
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.margin, Edges { top: 0, right: 2, bottom: 0, left: 2 });
        assert_eq!(
            style.margin_percent,
            Edges { top: 10, right: 0, bottom: 10, left: 0 }
        );
        assert_eq!(style.padding, Edges::default());
        assert_eq!(
            style.padding_percent,
            Edges { top: 5, right: 5, bottom: 5, left: 5 }
        );
        let sided = compute_style(
            &el("div", &[("class", "a")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(sided.padding_percent.left, 25);
        assert_eq!(sided.padding.left, 0);
    }

    #[test]
    fn auto_margins_clear_percentage_sides() {
        let sheet = StyleSheet::parse("div { margin: 10% auto }");
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(
            style.margin_percent,
            Edges { top: 10, right: 0, bottom: 10, left: 0 }
        );
        assert!(style.margin_left_auto && style.margin_right_auto);
    }

    #[test]
    fn parses_border_shorthand_sides_and_color() {
        let sheet = StyleSheet::parse(
            "div { border: 2px solid #ff0000; border-left: 0; border-color: #0000ff }",
        );
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.border, Edges { top: 2, right: 2, bottom: 2, left: 0 });
        assert_eq!(style.border_color, Some(Color::rgba(0, 0, 255, 255)));

        let none = StyleSheet::parse("div { border: 4px solid red; border: none }");
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &none);
        assert_eq!(style.border, Edges::default());
    }

    #[test]
    fn default_display_marks_blocks_and_hidden_tags() {
        assert_eq!(default_display("div"), Display::Block);
        assert_eq!(default_display("span"), Display::Inline);
        assert_eq!(default_display("style"), Display::None);
        let sheet = StyleSheet::parse("span { display: inline-block }");
        let style = compute_style(&el("span", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.display, Display::InlineBlock);
    }

    #[test]
    fn hidden_attribute_maps_to_display_none() {
        let sheet = StyleSheet::default();
        let hidden = compute_style(
            &el("div", &[("hidden", "")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(hidden.display, Display::None);
        // An author `display` rule still wins over the UA `[hidden]` rule.
        let sheet = StyleSheet::parse(".open { display: block }");
        let open = compute_style(
            &el("div", &[("hidden", ""), ("class", "open")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(open.display, Display::Block);
    }

    #[test]
    fn form_controls_get_ua_box_defaults() {
        let empty = StyleSheet::default();
        let input = compute_style(
            &el("input", &[("type", "text")]),
            &[],
            &ComputedStyle::initial(),
            &empty,
        );
        assert_eq!(input.display, Display::InlineBlock);
        assert_eq!(input.border.top, 1);
        assert_eq!(input.width, Some(Length::Px(100)));
        assert_eq!(input.background, Some(Color::WHITE));

        let checkbox = compute_style(
            &el("input", &[("type", "checkbox")]),
            &[],
            &ComputedStyle::initial(),
            &empty,
        );
        assert_eq!(checkbox.width, Some(Length::Px(10)));
        assert_eq!(checkbox.height, Some(10));

        let hidden = compute_style(
            &el("input", &[("type", "hidden")]),
            &[],
            &ComputedStyle::initial(),
            &empty,
        );
        assert_eq!(hidden.display, Display::None);

        let sheet = StyleSheet::parse("input { display: inline; background: #ff0000; }");
        let overridden = compute_style(
            &el("input", &[("type", "text")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(overridden.display, Display::Inline);
        assert_eq!(overridden.background, Some(Color::rgba(255, 0, 0, 255)));
    }

    #[test]
    fn replaced_elements_get_ua_boxes_and_attribute_dimensions() {
        let sheet = StyleSheet::parse("#css { width: 8px; height: 4px; } ");
        let img = el("img", &[("width", "20"), ("height", "10")]);
        let style = compute_style(&img, &[], &ComputedStyle::initial(), &style_sheet_empty());
        assert_eq!(style.display, Display::InlineBlock);
        assert_eq!(style.width, Some(Length::Px(20)));
        assert_eq!(style.height, Some(10));
        assert!(style.background.is_none(), "an img box has no grey UA background");

        // CSS rules override the presentational attributes.
        let overridden = el("img", &[("id", "css"), ("width", "20")]);
        let style = compute_style(&overridden, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.width, Some(Length::Px(8)));
        assert_eq!(style.height, Some(4));

        let default = el("img", &[]);
        let style = compute_style(&default, &[], &ComputedStyle::initial(), &style_sheet_empty());
        assert_eq!(style.width, Some(Length::Px(16)));
        assert_eq!(style.height, Some(16));

        let canvas = el("canvas", &[]);
        let style = compute_style(&canvas, &[], &ComputedStyle::initial(), &style_sheet_empty());
        assert_eq!(style.display, Display::InlineBlock);
        assert_eq!(style.width, Some(Length::Px(300)));
        assert_eq!(style.height, Some(150));
    }

    #[test]
    fn replaced_elements_track_the_attribute_ratio_until_css_overrides_it() {
        let sheet = StyleSheet::parse(
            ".w { width: 40px; } .h { height: 12px; } .r { aspect-ratio: 1 / 1; }",
        );
        let img = el("img", &[("class", "w"), ("width", "20"), ("height", "10")]);
        let style = compute_style(&img, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.width, Some(Length::Px(40)));
        assert_eq!(style.height, Some(10));
        assert_eq!(style.replaced_intrinsic_size, Some((20, 10)));

        let forced = el("img", &[("class", "w h"), ("width", "20"), ("height", "10")]);
        let style = compute_style(&forced, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.height, Some(12));
        assert_eq!(style.replaced_intrinsic_size, None);

        let ratio = el("img", &[("class", "r"), ("width", "20"), ("height", "10")]);
        let style = compute_style(&ratio, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.replaced_intrinsic_size, None);

        let single = el("img", &[("width", "20")]);
        let style = compute_style(&single, &[], &ComputedStyle::initial(), &style_sheet_empty());
        assert_eq!(style.replaced_intrinsic_size, None);
    }

    fn style_sheet_empty() -> StyleSheet {
        StyleSheet::default()
    }

    #[test]
    fn parses_text_transform_and_inherits_it() {
        let sheet = StyleSheet::parse(
            ".u { text-transform: uppercase } .l { text-transform: lowercase } .c { text-transform: capitalize } .n { text-transform: none }",
        );
        let upper = compute_style(
            &el("p", &[("class", "u")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(upper.text_transform, TextTransform::Uppercase);
        let inherited = ComputedStyle::for_tag("span", &upper);
        assert_eq!(inherited.text_transform, TextTransform::Uppercase);
        let lower = compute_style(
            &el("p", &[("class", "l")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(lower.text_transform, TextTransform::Lowercase);
        let capitalize = compute_style(
            &el("p", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(capitalize.text_transform, TextTransform::Capitalize);
        let none = compute_style(
            &el("p", &[("class", "n")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(none.text_transform, TextTransform::None);
    }

    #[test]
    fn parses_box_sizing_and_min_max_height() {
        let sheet = StyleSheet::parse(
            ".b { box-sizing: border-box; min-height: 12px; max-height: 40px } .c { box-sizing: content-box }",
        );
        let border = compute_style(
            &el("div", &[("class", "b")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(border.box_sizing, BoxSizing::BorderBox);
        assert_eq!(border.min_height, Some(12));
        assert_eq!(border.max_height, Some(40));
        let content = compute_style(
            &el("div", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(content.box_sizing, BoxSizing::ContentBox);
        assert_eq!(content.min_height, None);
    }

    #[test]
    fn background_none_clears_the_color_and_image() {
        let sheet = StyleSheet::parse(
            ".chip { background-color: #ff0000; background-image: linear-gradient(#ffffff, #000000); } \
             .plain { background: none; }",
        );
        let style = compute_style(
            &el("div", &[("class", "chip plain")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert!(style.background.is_none());
        assert!(style.background_image.is_none());
        assert_eq!(style.background_url, ContentString::EMPTY);
    }

    #[test]
    fn custom_properties_keep_new_values_when_the_store_is_full() {
        let mut custom = CustomProperties::new();
        for i in 0..MAX_CUSTOM_PROPERTIES {
            custom.set(&format!("--v{i}"), &format!("{i}"));
        }
        custom.set("--appt-dark", "#2fca48");
        custom.set("--appt-dark-ink", "#000000");
        assert_eq!(custom.get("--appt-dark"), Some("#2fca48"));
        assert_eq!(custom.get("--appt-dark-ink"), Some("#000000"));
    }

    #[test]
    fn dark_theme_appt_tint_beats_an_inline_background() {
        let sheet = StyleSheet::parse(
            "body.dark_theme [data-appt-tint] { background-color: var(--appt-dark) !important; color: var(--appt-dark-ink) !important; }",
        );
        let body = el("body", &[("class", "dark_theme")]);
        let bar = el(
            "div",
            &[
                ("class", "top_navbar"),
                ("data-appt-tint", "yes"),
                (
                    "style",
                    "--appt-dark:#2fca48;--appt-dark-ink:#000000;background-color:#c5f1f1;",
                ),
            ],
        );
        let style = compute_style(&bar, &[&body], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.background, Some(Color::rgba(47, 202, 72, 255)));
        assert_eq!(style.color, Color::rgba(0, 0, 0, 255));
    }

    #[test]
    fn ua_typography_sets_heading_sizes_margins_and_list_indent() {
        let sheet = StyleSheet::default();
        let initial = ComputedStyle::initial();
        let h1 = compute_style(&el("h1", &[]), &[], &initial, &sheet);
        assert_eq!(h1.font_scale, 2);
        assert_eq!(h1.margin.top, 7);
        let h3 = compute_style(&el("h3", &[]), &[], &initial, &sheet);
        assert_eq!(h3.font_scale, 1);
        assert_eq!(h3.margin.top, 4);
        let ul = compute_style(&el("ul", &[]), &[], &initial, &sheet);
        assert_eq!(ul.padding.left, 14);
        let quote = compute_style(&el("blockquote", &[]), &[], &initial, &sheet);
        assert_eq!(quote.margin.left, 14);
        let hr = compute_style(&el("hr", &[]), &[], &initial, &sheet);
        assert_eq!(hr.border.top, 1);
        let overridden = StyleSheet::parse("h1 { font-size: 7px; margin: 0 }");
        let h1 = compute_style(&el("h1", &[]), &[], &initial, &overridden);
        assert_eq!(h1.font_scale, 1);
        assert_eq!(h1.margin.top, 0);
    }

    #[test]
    fn parses_vertical_align() {
        let sheet = StyleSheet::parse(
            ".t { vertical-align: top } .m { vertical-align: middle } .b { vertical-align: bottom } .d { vertical-align: baseline } .p { vertical-align: 4px } .n { vertical-align: -2px } .q { vertical-align: 50% }",
        );
        let check = |class: &str, expected: VerticalAlign| {
            let style = compute_style(
                &el("span", &[("class", class)]),
                &[],
                &ComputedStyle::initial(),
                &sheet,
            );
            assert_eq!(style.vertical_align, expected);
        };
        check("t", VerticalAlign::Top);
        check("m", VerticalAlign::Middle);
        check("b", VerticalAlign::Bottom);
        check("d", VerticalAlign::Baseline);
        check("p", VerticalAlign::Length(4));
        check("n", VerticalAlign::Length(-2));
        check("q", VerticalAlign::Percent(50));
    }

    #[test]
    fn parses_text_indent_and_inherits() {
        let sheet = StyleSheet::parse(".i { text-indent: 10px } .z { text-indent: 0 }");
        let indented = compute_style(
            &el("div", &[("class", "i")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(indented.text_indent, 10);
        let child = compute_style(&el("span", &[]), &[], &indented, &sheet);
        assert_eq!(child.text_indent, 10);
        let zero = compute_style(
            &el("div", &[("class", "z")]),
            &[],
            &indented,
            &sheet,
        );
        assert_eq!(zero.text_indent, 0);
    }

    #[test]
    fn parses_white_space_and_inherits() {
        let sheet = StyleSheet::parse(".n { white-space: nowrap } .w { white-space: normal }");
        let nowrap = compute_style(
            &el("div", &[("class", "n")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(nowrap.white_space, WhiteSpace::Nowrap);
        let child = compute_style(&el("span", &[]), &[], &nowrap, &sheet);
        assert_eq!(child.white_space, WhiteSpace::Nowrap);
        let normal = compute_style(
            &el("div", &[("class", "w")]),
            &[],
            &nowrap,
            &sheet,
        );
        assert_eq!(normal.white_space, WhiteSpace::Normal);
    }

    #[test]
    fn parses_pre_whitespace_modes_and_inherits() {
        let sheet = StyleSheet::parse(
            ".p { white-space: pre } .pw { white-space: pre-wrap } .pl { white-space: pre-line }",
        );
        for (class, mode) in [
            ("p", WhiteSpace::Pre),
            ("pw", WhiteSpace::PreWrap),
            ("pl", WhiteSpace::PreLine),
        ] {
            let styled = compute_style(
                &el("div", &[("class", class)]),
                &[],
                &ComputedStyle::initial(),
                &sheet,
            );
            assert_eq!(styled.white_space, mode);
            let child = compute_style(&el("span", &[]), &[], &styled, &sheet);
            assert_eq!(child.white_space, mode);
        }
    }

    #[test]
    fn parses_line_height_and_inherits() {
        let sheet = StyleSheet::parse(
            ".f { line-height: 1.5 } .p { line-height: 18px } .n { line-height: normal }",
        );
        let factor = compute_style(
            &el("div", &[("class", "f")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(factor.line_height, LineHeight::Factor(150));
        let child = compute_style(&el("span", &[]), &[], &factor, &sheet);
        assert_eq!(child.line_height, LineHeight::Factor(150));
        let px = compute_style(
            &el("div", &[("class", "p")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(px.line_height, LineHeight::Px(18));
        let normal = compute_style(
            &el("div", &[("class", "n")]),
            &[],
            &px,
            &sheet,
        );
        assert_eq!(normal.line_height, LineHeight::Normal);
    }

    #[test]
    fn parses_list_style_and_inherits() {
        let sheet = StyleSheet::parse(
            ".d { list-style-type: decimal } .n { list-style: none } .c { list-style-type: circle } .i { list-style-type: disc inside }",
        );
        let decimal = compute_style(
            &el("ul", &[("class", "d")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(decimal.list_style, ListStyle::Decimal);
        let item = compute_style(&el("li", &[]), &[], &decimal, &sheet);
        assert_eq!(item.list_style, ListStyle::Decimal);
        let none = compute_style(
            &el("ol", &[("class", "n")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(none.list_style, ListStyle::None);
        let circle = compute_style(
            &el("ul", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(circle.list_style, ListStyle::Disc);
        let disc = compute_style(
            &el("ul", &[("class", "i")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(disc.list_style, ListStyle::Disc);
        let default_ul = ComputedStyle::for_tag("ul", &ComputedStyle::initial());
        assert_eq!(default_ul.list_style, ListStyle::Disc);
        let default_ol = ComputedStyle::for_tag("ol", &ComputedStyle::initial());
        assert_eq!(default_ol.list_style, ListStyle::Decimal);
    }

    #[test]
    fn parses_opacity_and_does_not_inherit() {
        let sheet = StyleSheet::parse(".h { opacity: 0.5 } .z { opacity: 0 } .o { opacity: 1 }");
        let half = compute_style(
            &el("div", &[("class", "h")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(half.opacity, 50);
        let child = compute_style(&el("span", &[]), &[], &half, &sheet);
        assert_eq!(child.opacity, 100);
        let zero = compute_style(
            &el("div", &[("class", "z")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(zero.opacity, 0);
        let opaque = compute_style(
            &el("div", &[("class", "o")]),
            &[],
            &half,
            &sheet,
        );
        assert_eq!(opaque.opacity, 100);
    }

    #[test]
    fn parses_text_decoration_and_inherits() {
        let sheet = StyleSheet::parse(
            ".u { text-decoration: underline } .t { text-decoration: underline line-through overline } .n { text-decoration: none }",
        );
        let underline = compute_style(
            &el("div", &[("class", "u")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert!(underline.text_decoration.underline);
        assert!(!underline.text_decoration.line_through);
        let child = compute_style(
            &el("span", &[]),
            &[],
            &underline,
            &sheet,
        );
        assert!(child.text_decoration.underline);
        let all = compute_style(
            &el("div", &[("class", "t")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert!(all.text_decoration.underline);
        assert!(all.text_decoration.line_through);
        assert!(all.text_decoration.overline);
        let none = compute_style(
            &el("div", &[("class", "n")]),
            &[],
            &all,
            &sheet,
        );
        assert!(!none.text_decoration.underline);
    }

    #[test]
    fn parses_text_decoration_color_and_style() {
        let sheet = StyleSheet::parse(
            ".c { text-decoration: underline dotted #ff0000; } \
             .s { text-decoration: dashed; text-decoration-color: #0000ff; } \
             .l { text-decoration: underline double; }",
        );
        let colored = compute_style(
            &el("div", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert!(colored.text_decoration.underline);
        assert_eq!(colored.text_decoration.style, TextDecorationStyle::Dotted);
        assert_eq!(colored.text_decoration.color, Some(Color::rgba(255, 0, 0, 255)));
        let separated = compute_style(
            &el("div", &[("class", "s")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(separated.text_decoration.style, TextDecorationStyle::Dashed);
        assert_eq!(separated.text_decoration.color, Some(Color::rgba(0, 0, 255, 255)));
        let doubled = compute_style(
            &el("div", &[("class", "l")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert!(doubled.text_decoration.underline);
        assert_eq!(doubled.text_decoration.style, TextDecorationStyle::Double);
        assert_eq!(doubled.text_decoration.color, None);
    }

    #[test]
    fn parses_inset_env_and_color_mix() {
        let initial = ComputedStyle::initial();
        let sheet = StyleSheet::parse(
            ".a { position: absolute; inset: 1px 2px 3px 4px; } \
             .b { inset: 0; } \
             .c { inset: auto 5%; } \
             .d { display: contents; }",
        );
        let a = compute_style(
            &el("div", &[("class", "a")]),
            &[],
            &initial,
            &sheet,
        );
        assert_eq!(
            (a.top, a.right, a.bottom, a.left),
            (
                Some(Length::Px(1)),
                Some(Length::Px(2)),
                Some(Length::Px(3)),
                Some(Length::Px(4))
            )
        );
        let b = compute_style(
            &el("div", &[("class", "b")]),
            &[],
            &initial,
            &sheet,
        );
        assert_eq!(
            (b.top, b.right, b.bottom, b.left),
            (
                Some(Length::Px(0)),
                Some(Length::Px(0)),
                Some(Length::Px(0)),
                Some(Length::Px(0))
            )
        );
        let c = compute_style(
            &el("div", &[("class", "c")]),
            &[],
            &initial,
            &sheet,
        );
        assert_eq!(c.top, None);
        assert_eq!(c.bottom, None);
        assert_eq!(c.right, Some(Length::Percent(5)));
        assert_eq!(c.left, Some(Length::Percent(5)));
        let d = compute_style(
            &el("div", &[("class", "d")]),
            &[],
            &initial,
            &sheet,
        );
        assert_eq!(d.display, Display::Contents);

        let resolved = resolve_custom_properties(
            "calc(25px + env(safe-area-inset-bottom, 0px))",
            &initial.custom,
        );
        assert_eq!(resolved, "calc(25px + 0px)");

        let mixed = parse_color("color-mix(in srgb, #4f8cff 16%, #ffffff)").expect("color-mix");
        assert_eq!((mixed.r, mixed.g, mixed.b, mixed.a), (227, 237, 255, 255));
        let transparent = parse_color("color-mix(in srgb, #4f8cff 10%, transparent)")
            .expect("transparent color-mix");
        assert_eq!(
            (transparent.r, transparent.g, transparent.b, transparent.a),
            (79, 140, 255, 26)
        );
    }

    #[test]
    fn audit_20261228_style_hardening() {
        let initial = ComputedStyle::initial();
        // inset shorthand keeps calc() together as one side.
        let sheet = StyleSheet::parse(".a { inset: calc(100% - 10px) 0; }");
        let a = compute_style(&el("div", &[("class", "a")]), &[], &initial, &sheet);
        assert_eq!(a.top, Some(Length::Calc { px: -10, percent: 100 }));
        assert_eq!(a.right, Some(Length::Px(0)));
        // env(): a defined name ignores its fallback, an unknown name uses
        // it (recursively, commas included), and a merely-prefixed name is
        // not defined.
        let env = |value: &str| resolve_custom_properties(value, &initial.custom);
        assert_eq!(env("env(safe-area-inset-bottom, 20px)"), "0px");
        assert_eq!(env("env(safe-area-inset-foo, 20px)"), "20px");
        assert_eq!(env("env(--nope, env(safe-area-inset-top, 3px))"), "0px");
        assert_eq!(env("env(--nope, 1px, 2px)"), "1px,2px");
        // color-mix: both-percent alpha multiplier, multi-byte whitespace
        // (U+00A0) must not panic, NaN% is rejected.
        let halved = parse_color("color-mix(in srgb, red 25%, blue 25%)").expect("half mix");
        assert_eq!((halved.r, halved.b, halved.a), (128, 128, 128));
        let nbsp = parse_color("color-mix(in srgb, red\u{a0}20%, blue)").expect("nbsp mix");
        assert_eq!(nbsp.a, 255);
        assert_eq!(parse_color("color-mix(in srgb, red NaN%, blue)"), None);
        assert_eq!(parse_color("color-mix(in srgb, red 150%, blue)"), None);
        // Border-radius longhands update the percent side too, in cascade.
        let sheet = StyleSheet::parse(
            ".a { border-radius: 50%; border-top-left-radius: 5px; } \
             .b { border-top-left-radius: 20%; }",
        );
        let a = compute_style(&el("div", &[("class", "a")]), &[], &initial, &sheet);
        assert_eq!((a.border_radius[0], a.border_radius_pct[0]), (5, -1));
        assert_eq!(a.border_radius_pct[1], 50);
        let b = compute_style(&el("div", &[("class", "b")]), &[], &initial, &sheet);
        assert_eq!((b.border_radius[0], b.border_radius_pct[0]), (0, 20));
        // calc() nesting is depth-capped instead of overflowing the stack.
        let deep = format!("calc({}1px{})", "(".repeat(200), ")".repeat(200));
        assert_eq!(parse_length_unit(&deep), None);
        assert!(parse_length_unit("calc(((1px + 2px)))").is_some());
        // Branching var() fan-out is budget-capped (6 refs x 5 deep would
        // otherwise expand to thousands of leaves per substitution node).
        let mut custom = CustomProperties::new();
        custom.set("--v0", "x");
        for i in 1..6 {
            let value = format!("var(--v{}) ", i - 1).repeat(6);
            custom.set(&format!("--v{i}"), value.trim());
        }
        let resolved = resolve_custom_properties("var(--v5)", &custom);
        assert!(resolved.len() < 100_000, "bounded expansion, got {}", resolved.len());
        // ContentString always overwrites and truncates at 255 bytes.
        let mut content = ContentString::default();
        content.set(&"a".repeat(300));
        assert_eq!(content.as_str().len(), 255);
        content.set("x");
        assert_eq!(content.as_str(), "x");
    }

    #[test]
    fn pointer_events_parse_and_inherit() {
        let initial = ComputedStyle::initial();
        let sheet = StyleSheet::parse(
            ".off { pointer-events: none; } .on { pointer-events: all; } .auto { pointer-events: auto; }",
        );
        let off = compute_style(&el("div", &[("class", "off")]), &[], &initial, &sheet);
        assert!(!off.pointer_events);

        let inherited = ComputedStyle::for_tag("span", &off);
        assert!(!inherited.pointer_events, "pointer-events inherits none");

        let all = compute_style(&el("button", &[("class", "on")]), &[], &off, &sheet);
        assert!(all.pointer_events, "all re-enables hit testing");

        let auto = compute_style(&el("span", &[("class", "auto")]), &[], &off, &sheet);
        assert!(auto.pointer_events, "auto re-enables hit testing");

        let default = compute_style(&el("div", &[]), &[], &initial, &sheet);
        assert!(default.pointer_events);
    }

    #[test]
    fn parses_background_repeat_position_and_size() {
        let sheet = StyleSheet::parse(
            ".a { background-repeat: no-repeat; background-position: right bottom; background-size: cover; } \
             .b { background-repeat: repeat-x; background-position: 4px 50%; background-size: 10px 20px; } \
             .c { background-position: top; background-size: contain; }",
        );
        let a = compute_style(
            &el("div", &[("class", "a")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert!(!a.background_repeat_x);
        assert!(!a.background_repeat_y);
        assert_eq!(
            a.background_position,
            (Length::Percent(100), Length::Percent(100))
        );
        assert_eq!(a.background_size, BackgroundSize::Cover);

        let b = compute_style(
            &el("div", &[("class", "b")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert!(b.background_repeat_x);
        assert!(!b.background_repeat_y);
        assert_eq!(
            b.background_position,
            (Length::Px(4), Length::Percent(50))
        );
        assert_eq!(
            b.background_size,
            BackgroundSize::Explicit {
                width: Some(Length::Px(10)),
                height: Some(Length::Px(20)),
            }
        );

        let c = compute_style(
            &el("div", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(c.background_position, (Length::Percent(50), Length::Percent(0)));
        assert_eq!(c.background_size, BackgroundSize::Contain);
    }

    #[test]
    fn parses_border_style_and_shorthand() {
        let sheet = StyleSheet::parse(
            ".d { border: 2px dashed #ff0000 } .p { border-style: dotted } .n { border-style: none }",
        );
        let dashed = compute_style(
            &el("div", &[("class", "d")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(dashed.border_style, BorderStyle::Dashed);
        assert_eq!(dashed.border.top, 2);
        assert_eq!(dashed.border_color, Some(Color::rgba(255, 0, 0, 255)));
        let dotted = compute_style(
            &el("div", &[("class", "p")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(dotted.border_style, BorderStyle::Dotted);
        let none = compute_style(
            &el("div", &[("class", "n")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(none.border_style, BorderStyle::None);
    }

    #[test]
    fn parses_border_radius() {
        assert_eq!(
            parse_length_unit("calc(12px * .5)"),
            Some(Length::Calc { px: 6, percent: 0 }),
            "leading-dot decimal in calc"
        );
        assert_eq!(
            parse_length_unit("calc(12px * 0.5)"),
            Some(Length::Calc { px: 6, percent: 0 })
        );
        let sheet = StyleSheet::parse(
            ".r { border-radius: 4px } .n { border-radius: 0 } \
             .c { border-radius: 1px 2px 3px 4px } .t { border-radius: 2px 6px } \
             .l { border-top-left-radius: 5px } \
             .v { --corner: 12px; border-radius: calc(var(--corner, 12px) * .5) } \
             .k { border-radius: calc(12px * .75) } \
             .p { border-radius: calc(50% * .5) } \
             .x { border-radius: calc(50% + 2px) } \
             .y { --base: 12px; --corner: var(--base, 10px); border-radius: calc(var(--corner, 12px) * .5) }",
        );
        let rounded = compute_style(
            &el("div", &[("class", "r")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(rounded.border_radius, [4, 4, 4, 4]);
        let none = compute_style(
            &el("div", &[("class", "n")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(none.border_radius, [0, 0, 0, 0]);
        let corners = compute_style(
            &el("div", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(corners.border_radius, [1, 2, 3, 4]);
        let two = compute_style(
            &el("div", &[("class", "t")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(two.border_radius, [2, 6, 2, 6]);
        let longhand = compute_style(
            &el("div", &[("class", "l")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(longhand.border_radius, [5, 0, 0, 0]);
        let themed = compute_style(
            &el("div", &[("class", "v")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(themed.border_radius, [6, 6, 6, 6], "calc(var(...) * .5) resolves to pixels");
        assert_eq!(themed.border_radius_pct, [-1; 4]);
        let nested = compute_style(
            &el("div", &[("class", "y")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(
            nested.border_radius,
            [6, 6, 6, 6],
            "a custom property that is itself a var() resolves transitively"
        );
        let scaled = compute_style(
            &el("div", &[("class", "k")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(scaled.border_radius, [9, 9, 9, 9], "calc(12px * .75) resolves to 9px");
        let percent_calc = compute_style(
            &el("div", &[("class", "p")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(percent_calc.border_radius, [0; 4]);
        assert_eq!(percent_calc.border_radius_pct, [25; 4], "a percentage calc keeps the percent");
        let mixed = compute_style(
            &el("div", &[("class", "x")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(mixed.border_radius, [0; 4], "an unrepresentable mixed calc is still dropped");
        assert_eq!(mixed.border_radius_pct, [-1; 4]);

        let themed_sheet = StyleSheet::parse(
            ".t { border-radius: 3px } \
             :where(button, img[class*=\"thumb\"], .jonathan) { border-radius: 12px }",
        );
        let thumb = compute_style(
            &el("img", &[("class", "t tiny_thumb")]),
            &[],
            &ComputedStyle::initial(),
            &themed_sheet,
        );
        assert_eq!(
            thumb.border_radius,
            [3, 3, 3, 3],
            "a comma inside :where() must not leak img[class*=thumb] as a top-level selector"
        );
    }

    #[test]
    fn parses_overflow() {
        let sheet = StyleSheet::parse(
            ".h { overflow: hidden } .s { overflow: scroll } .v { overflow: visible } \
             .x { overflow-x: auto } .b { overflow-x: hidden; overflow-y: scroll } \
             .c { overflow: clip } .t { overflow: hidden scroll } .y { overflow: clip visible }",
        );
        let hidden = compute_style(
            &el("div", &[("class", "h")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(hidden.overflow_x, Overflow::Hidden);
        assert_eq!(hidden.overflow_y, Overflow::Hidden);
        let scroll = compute_style(
            &el("div", &[("class", "s")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(scroll.overflow_x, Overflow::Scroll);
        assert_eq!(scroll.overflow_y, Overflow::Scroll);
        let visible = compute_style(
            &el("div", &[("class", "v")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(visible.overflow_x, Overflow::Visible);
        assert_eq!(visible.overflow_y, Overflow::Visible);
        let auto = compute_style(
            &el("div", &[("class", "x")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(auto.overflow_x, Overflow::Auto);
        assert_eq!(auto.overflow_y, Overflow::Visible);
        let both = compute_style(
            &el("div", &[("class", "b")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(both.overflow_x, Overflow::Hidden);
        assert_eq!(both.overflow_y, Overflow::Scroll);
        let clip = compute_style(
            &el("div", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(clip.overflow_x, Overflow::Clip);
        assert_eq!(clip.overflow_y, Overflow::Clip);
        let two = compute_style(
            &el("div", &[("class", "t")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(two.overflow_x, Overflow::Hidden);
        assert_eq!(two.overflow_y, Overflow::Scroll);
        let clip_x = compute_style(
            &el("div", &[("class", "y")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(clip_x.overflow_x, Overflow::Clip);
        assert_eq!(clip_x.overflow_y, Overflow::Visible);
    }

    #[test]
    fn parses_text_overflow() {
        let sheet = StyleSheet::parse(
            ".e { text-overflow: ellipsis } .c { text-overflow: ellipsis; text-overflow: clip } .n { } ",
        );
        let ellipsis = compute_style(
            &el("div", &[("class", "e")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(ellipsis.text_overflow, TextOverflow::Ellipsis);
        let clip = compute_style(
            &el("div", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(clip.text_overflow, TextOverflow::Clip);
        let default = compute_style(
            &el("div", &[("class", "n")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(default.text_overflow, TextOverflow::Clip);
    }

    #[test]
    fn parses_position_and_offsets() {
        let sheet = StyleSheet::parse(
            ".r { position: relative; top: 4px; left: 50% } .a { position: absolute; right: 6px; bottom: 2px } .f { position: fixed } .s { position: static }",
        );
        let relative = compute_style(
            &el("div", &[("class", "r")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(relative.position, Position::Relative);
        assert_eq!(relative.top, Some(Length::Px(4)));
        assert_eq!(relative.left, Some(Length::Percent(50)));
        let absolute = compute_style(
            &el("div", &[("class", "a")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(absolute.position, Position::Absolute);
        assert_eq!(absolute.right, Some(Length::Px(6)));
        assert_eq!(absolute.bottom, Some(Length::Px(2)));
        let fixed = compute_style(
            &el("div", &[("class", "f")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(fixed.position, Position::Fixed);
        let file = compute_style(
            &el("div", &[("class", "s")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(file.position, Position::Static);
    }

    #[test]
    fn parses_float_and_clear() {
        let sheet = StyleSheet::parse(
            ".l { float: left; clear: both } .r { float: right; clear: right } .n { float: none; clear: none }",
        );
        let left = compute_style(&el("div", &[("class", "l")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(left.float, FloatSide::Left);
        assert_eq!(left.clear, Clear::Both);
        let right = compute_style(&el("div", &[("class", "r")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(right.float, FloatSide::Right);
        assert_eq!(right.clear, Clear::Right);
        let none = compute_style(&el("div", &[("class", "n")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(none.float, FloatSide::None);
        assert_eq!(none.clear, Clear::None);
    }

    #[test]
    fn parses_flex_display_direction_alignment_and_gap() {
        let sheet = StyleSheet::parse(
            "div { display: flex; flex-direction: column-reverse; justify-content: space-between; \
             align-items: center; gap: 4px 10px; }\n\
             span { display: inline-flex; flex-direction: row-reverse; justify-content: space-evenly; \
             align-items: flex-end; row-gap: 2px; column-gap: 6px }"
        );
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.display, Display::Flex);
        assert_eq!(style.flex_direction, FlexDirection::ColumnReverse);
        assert_eq!(style.justify_content, JustifyContent::SpaceBetween);
        assert_eq!(style.align_items, AlignItems::Center);
        assert_eq!(style.row_gap, 4);
        assert_eq!(style.column_gap, 10);

        let inline = compute_style(&el("span", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(inline.display, Display::Flex);
        assert_eq!(inline.flex_direction, FlexDirection::RowReverse);
        assert_eq!(inline.justify_content, JustifyContent::SpaceEvenly);
        assert_eq!(inline.align_items, AlignItems::FlexEnd);
        assert_eq!(inline.row_gap, 2);
        assert_eq!(inline.column_gap, 6);
    }

    #[test]
    fn parses_flex_wrap() {
        let sheet = StyleSheet::parse(
            "div { flex-wrap: wrap } .r { flex-wrap: wrap-reverse } .n { flex-wrap: nowrap }",
        );
        let wrap = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(wrap.flex_wrap, FlexWrap::Wrap);
        let reverse = compute_style(
            &el("div", &[("class", "r")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(reverse.flex_wrap, FlexWrap::WrapReverse);
        let none = compute_style(
            &el("div", &[("class", "n")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(none.flex_wrap, FlexWrap::NoWrap);
        assert_eq!(ComputedStyle::initial().flex_wrap, FlexWrap::NoWrap);
        assert_eq!(
            ComputedStyle::for_tag("div", &ComputedStyle::initial()).flex_wrap,
            FlexWrap::NoWrap
        );
    }

    #[test]
    fn parses_flex_grow_shrink_basis_and_shorthand() {
        let sheet = StyleSheet::parse(
            "div { flex: 2 } span { flex-grow: 0.5; flex-shrink: 2; flex-basis: 25% } \
             p { flex: 1 0 40px } em { flex: none }"
        );
        let div = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(div.flex_grow, 200);
        assert_eq!(div.flex_shrink, 100);
        assert_eq!(div.flex_basis, Some(Length::Px(0)));

        let span = compute_style(&el("span", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(span.flex_grow, 50);
        assert_eq!(span.flex_shrink, 200);
        assert_eq!(span.flex_basis, Some(Length::Percent(25)));

        let p = compute_style(&el("p", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(p.flex_grow, 100);
        assert_eq!(p.flex_shrink, 0);
        assert_eq!(p.flex_basis, Some(Length::Px(40)));

        let em = compute_style(&el("em", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(em.flex_grow, 0);
        assert_eq!(em.flex_shrink, 0);
        assert_eq!(em.flex_basis, None);
    }

    #[test]
    fn parses_grid_display_and_templates() {
        let sheet = StyleSheet::parse(
            "div { display: grid; grid-template-columns: 100px 1fr 2fr; \
             grid-template-rows: 40px auto 50%; }\n\
             span { display: inline-grid; grid-template-columns: repeat(3, 1fr); }\n\
             p { grid-template-columns: none; }"
        );
        let div = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(div.display, Display::Grid);
        assert_eq!(
            div.grid_columns.tracks(),
            &[GridTrack::Px(100), GridTrack::Fr(100), GridTrack::Fr(200)]
        );
        assert_eq!(
            div.grid_rows.tracks(),
            &[GridTrack::Px(40), GridTrack::Auto, GridTrack::Percent(50)]
        );

        let span = compute_style(&el("span", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(span.display, Display::Grid);
        assert_eq!(span.grid_columns.tracks(), &[GridTrack::Fr(100); 3]);
        assert!(span.grid_rows.is_empty());

        let p = compute_style(&el("p", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert!(p.grid_columns.is_empty());
        assert!(parse_grid_template("10px bogus").is_none());
        assert_eq!(
            parse_grid_template("repeat(2, 50px)").unwrap().tracks(),
            &[GridTrack::Px(50), GridTrack::Px(50)]
        );
    }

    #[test]
    fn parses_grid_item_placement_and_spans() {
        let sheet = StyleSheet::parse(
            "div { grid-column: 1 / 3; grid-row: span 2; }\n\
             .a { grid-column: span 2; }\n\
             .b { grid-column-start: 2; grid-column-end: 4; grid-row: 2; }\n\
             .c { grid-column: -1; }",
        );
        let div = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(div.grid_item.column_start, GridLine::Line(1));
        assert_eq!(div.grid_item.column_end, GridLine::Line(3));
        assert_eq!(div.grid_item.row_start, GridLine::Span(2));
        assert_eq!(div.grid_item.row_end, GridLine::Auto);

        let a = compute_style(
            &el("div", &[("class", "a")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(a.grid_item.column_start, GridLine::Span(2));
        assert_eq!(a.grid_item.column_end, GridLine::Auto);

        let b = compute_style(
            &el("div", &[("class", "b")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(b.grid_item.column_start, GridLine::Line(2));
        assert_eq!(b.grid_item.column_end, GridLine::Line(4));
        assert_eq!(b.grid_item.row_start, GridLine::Line(2));
        assert_eq!(b.grid_item.row_end, GridLine::Auto);

        let c = compute_style(
            &el("div", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(c.grid_item.column_start, GridLine::Line(-1));
    }

    #[test]
    fn parses_align_self_and_order_without_inheriting() {
        let sheet = StyleSheet::parse(
            ".a { align-self: center; order: 2; }\n\
             .b { align-self: auto; order: -1; }\n\
             .c { order: nope; }",
        );
        let a = compute_style(
            &el("div", &[("class", "a")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(a.align_self, Some(AlignItems::Center));
        assert_eq!(a.order, 2);
        let b = compute_style(
            &el("div", &[("class", "b")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(b.align_self, None);
        assert_eq!(b.order, -1);
        let c = compute_style(
            &el("div", &[("class", "c")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(c.order, 0);
        // Neither property inherits to a child.
        let child = compute_style(&el("span", &[]), &[], &a, &StyleSheet::parse(""));
        assert_eq!(child.align_self, None);
        assert_eq!(child.order, 0);
    }

    #[test]
    fn parses_text_align_justify() {
        let sheet = StyleSheet::parse("p { text-align: justify; }");
        let style = compute_style(&el("p", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.text_align, TextAlign::Justify);
    }

    #[test]
    fn parses_direction_and_unicode_bidi_with_inheritance() {
        let sheet = StyleSheet::parse(
            "p { direction: rtl; unicode-bidi: bidi-override; } \
             .pl { unicode-bidi: plaintext; }",
        );
        let rtl = compute_style(&el("p", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(rtl.direction, Direction::Rtl);
        assert_eq!(rtl.unicode_bidi, UnicodeBidi::BidiOverride);
        let child = compute_style(&el("span", &[]), &[], &rtl, &StyleSheet::parse(""));
        assert_eq!(child.direction, Direction::Rtl, "direction inherits");
        assert_eq!(
            child.unicode_bidi,
            UnicodeBidi::Normal,
            "unicode-bidi does not inherit"
        );
        let plain = compute_style(
            &el("p", &[("class", "pl")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(plain.unicode_bidi, UnicodeBidi::Plaintext);
    }

    #[test]
    fn font_family_var_keeps_the_whole_misc_stack() {
        let sheet = StyleSheet::parse(
            ":root { --jawnos-font: Georgia, serif; } body { font-family: var(--jawnos-font); }",
        );
        let root = el("html", &[]);
        let body = el("body", &[]);
        let root_style = compute_style(&root, &[], &ComputedStyle::initial(), &sheet);
        let body_style = compute_style(&body, &[&root], &root_style, &sheet);
        assert_eq!(body_style.font_family_css.as_str(), "Georgia, serif");
        assert_eq!(body_style.font_family, FontFamily::Proportional);
    }

    #[test]
    fn custom_properties_resolve_var_and_inherit() {
        let sheet = StyleSheet::parse(
            "p { --accent: #ff0000; color: var(--accent); \
             background-color: var(--missing, #00ff00); }",
        );
        let style = compute_style(&el("p", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.color, Color::rgba(255, 0, 0, 255));
        assert_eq!(style.background, Some(Color::rgba(0, 255, 0, 255)));
        assert_eq!(style.custom.get("--accent"), Some("#ff0000"));
        let child = compute_style(&el("span", &[]), &[], &style, &StyleSheet::parse(""));
        assert_eq!(child.custom.get("--accent"), Some("#ff0000"));
    }

    #[test]
    fn parses_per_side_borders_flex_flow_and_grid_template() {
        let sheet = StyleSheet::parse(
            "p { border: 2px solid; border-top-color: #ff0000; border-bottom-color: #0000ff; border-left-style: none; \
             flex-flow: column wrap; grid-template: 10px 20px / 30px 40px; }",
        );
        let style = compute_style(&el("p", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.border_colors[0], Some(Color::rgba(255, 0, 0, 255)));
        assert_eq!(style.border_colors[2], Some(Color::rgba(0, 0, 255, 255)));
        assert_eq!(style.border_styles[3], Some(BorderStyle::None));
        assert_eq!(style.flex_direction, FlexDirection::Column);
        assert_eq!(style.flex_wrap, FlexWrap::Wrap);
        assert_eq!(style.grid_rows.tracks[0], GridTrack::Px(10));
        assert_eq!(style.grid_rows.tracks[1], GridTrack::Px(20));
        assert_eq!(style.grid_columns.tracks[0], GridTrack::Px(30));
        assert_eq!(style.grid_columns.tracks[1], GridTrack::Px(40));
    }

    #[test]
    fn parses_font_properties_effects_and_grid_breadth() {
        let sheet = StyleSheet::parse(
            "p { font-family: monospace; font-weight: bold; font-style: italic; letter-spacing: 2px; \
             word-spacing: 3px; text-shadow: 1px 2px #ff0000; transform: translate(4px, 5px); \
             z-index: 7; align-content: space-between; grid-auto-flow: column dense; \
             grid-template-columns: minmax(10px, 1fr) repeat(auto-fit, 20px); }",
        );
        let style = compute_style(&el("p", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.font_family, FontFamily::Mono);
        assert_eq!(style.font_family_css.as_str(), "monospace");
        assert_eq!(style.font_weight, 700);
        assert_eq!(style.font_style, FontStyle::Italic);
        assert_eq!(style.letter_spacing, 2);
        assert_eq!(style.word_spacing, 3);
        assert_eq!(style.text_shadow.map(|s| (s.dx, s.dy)), Some((1, 2)));
        assert_eq!(style.transform_translate, Some((4, 5)));
        assert_eq!(style.z_index, 7);
        assert_eq!(style.align_content, JustifyContent::SpaceBetween);
        assert_eq!(style.grid_auto_flow, GridAutoFlow::DenseColumn);
        assert_eq!(style.grid_columns.tracks[0], GridTrack::Fr(100));
        assert_eq!(style.grid_columns.tracks[1], GridTrack::AutoFit(20));
        let child = compute_style(&el("span", &[]), &[], &style, &StyleSheet::parse(""));
        assert_eq!(child.font_family, FontFamily::Mono, "font inherits");
        assert_eq!(child.font_family_css.as_str(), "monospace", "font family list inherits");
        assert_eq!(child.transform_translate, None);
    }

    #[test]
    fn parses_word_break_and_overflow_wrap_and_inherits() {
        let sheet = StyleSheet::parse(
            ".all { word-break: break-all; }\n\
             .word { overflow-wrap: break-word; }\n\
             .wrap { word-wrap: break-word; }\n\
             .mixed { word-break: break-all; overflow-wrap: break-word; }\n\
             .plain { word-break: break-all; word-break: normal; }",
        );
        let class = |name: &str| {
            compute_style(
                &el("p", &[("class", name)]),
                &[],
                &ComputedStyle::initial(),
                &sheet,
            )
        };
        assert_eq!(class("all").word_break, WordBreak::BreakAll);
        assert_eq!(class("word").word_break, WordBreak::BreakWord);
        assert_eq!(class("wrap").word_break, WordBreak::BreakWord);
        assert_eq!(class("mixed").word_break, WordBreak::BreakAll);
        assert_eq!(class("plain").word_break, WordBreak::Normal);
        let child = compute_style(
            &el("span", &[]),
            &[],
            &class("all"),
            &StyleSheet::parse(""),
        );
        assert_eq!(child.word_break, WordBreak::BreakAll);
    }

    #[test]
    fn parses_visibility_and_inherits_with_override() {
        let sheet = StyleSheet::parse(
            "p { visibility: hidden; } .c { visibility: visible; } \
             .k { visibility: collapse; }",
        );
        let hidden = compute_style(&el("p", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(hidden.visibility, Visibility::Hidden);
        let child = compute_style(
            &el("span", &[("class", "c")]),
            &[],
            &hidden,
            &sheet,
        );
        assert_eq!(child.visibility, Visibility::Visible);
        let collapsed = compute_style(
            &el("div", &[("class", "k")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(collapsed.visibility, Visibility::Hidden);
    }

    #[test]
    fn house_user_stylesheet_overrides_site_and_inline_css() {
        let mut sheet = StyleSheet::parse(
            "body { color: #ff0000; } p { max-width: 100px; }",
        );
        sheet.apply_house_sheet();
        assert!(!sheet.user_rules.is_empty());
        let body = el("body", &[("style", "color: #ff0000")]);
        let style = compute_style(&body, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.color, parse_color("#111111").unwrap());
        let p = el("p", &[("style", "max-width: 100px")]);
        let style = compute_style(&p, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(style.max_width, Some(Length::Px(720)));
        sheet.clear_user_rules();
        assert!(sheet.user_rules.is_empty());
    }

    #[test]
    fn media_rules_apply_only_in_their_viewport() {
        let sheet = StyleSheet::parse(
            "div { color: #ff0000; } @media (min-width: 600px) { div { color: #0000ff; } }",
        );
        let raw = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(raw.color, Color::rgba(255, 0, 0, 255));
        let wide = sheet.for_viewport(700, 400);
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &wide);
        assert_eq!(style.color, Color::rgba(0, 0, 255, 255));
        let narrow = sheet.for_viewport(400, 800);
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &narrow);
        assert_eq!(style.color, Color::rgba(255, 0, 0, 255));
    }

    #[test]
    fn parses_calc_lengths_widths_and_margins() {
        assert_eq!(
            parse_length_unit("calc(100% - 20px)"),
            Some(Length::Calc {
                px: -20,
                percent: 100
            })
        );
        assert_eq!(
            parse_length_unit("calc(50% + 10px)"),
            Some(Length::Calc {
                px: 10,
                percent: 50
            })
        );
        assert_eq!(
            parse_length_unit("calc(2 * 15px)"),
            Some(Length::Calc {
                px: 30,
                percent: 0
            })
        );
        assert_eq!(
            parse_length_unit("calc((100% - 10px) / 2)"),
            Some(Length::Calc {
                px: -5,
                percent: 50
            })
        );
        assert_eq!(
            parse_length_unit("calc(0)"),
            Some(Length::Calc {
                px: 0,
                percent: 0
            })
        );
        assert_eq!(parse_length_unit("calc(5)"), None);
        assert_eq!(parse_length_unit("calc(10px * 10px)"), None);
        assert_eq!(parse_length_unit("calc(10px +)"), None);
        assert_eq!(
            parse_length_unit("calc(10em)"),
            Some(Length::CalcEm {
                px: 0,
                percent: 0,
                em: 1000,
                rem: 0
            })
        );

        let sheet = StyleSheet::parse(
            "div { width: calc(100% - 20px); margin: calc(10px + 5%) calc(2px * 3); padding-left: calc(10% + 4px) }",
        );
        let style = compute_style(&el("div", &[]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(
            style.width,
            Some(Length::Calc {
                px: -20,
                percent: 100
            })
        );
        assert_eq!(style.margin.top, 10);
        assert_eq!(style.margin_percent.top, 5);
        assert_eq!(style.margin.left, 6);
        assert_eq!(style.margin_percent.left, 0);
        assert_eq!(style.padding.left, 4);
        assert_eq!(style.padding_percent.left, 10);
    }

    #[test]
    fn parses_em_rem_and_min_max_clamp_lengths() {
        assert_eq!(parse_length_unit("2em"), Some(Length::Em(200)));
        assert_eq!(parse_length_unit("1.5rem"), Some(Length::Rem(150)));
        assert_eq!(parse_length_unit("0.5em"), Some(Length::Em(50)));
        assert_eq!(parse_length_unit("rem"), None);
        assert_eq!(parse_length_unit("em"), None);
        assert_eq!(
            parse_length_unit("calc(2em + 10px)"),
            Some(Length::CalcEm {
                px: 10,
                percent: 0,
                em: 200,
                rem: 0
            })
        );
        let px10 = LinearLength {
            px: 10,
            percent: 0,
            em: 0,
            rem: 0,
        };
        let em2 = LinearLength {
            px: 0,
            percent: 0,
            em: 200,
            rem: 0,
        };
        assert_eq!(
            parse_length_unit("min(10px, 2em)"),
            Some(Length::Min(px10, em2))
        );
        assert_eq!(
            parse_length_unit("max(50%, 10px)"),
            Some(Length::Max(
                LinearLength {
                    px: 0,
                    percent: 50,
                    em: 0,
                    rem: 0
                },
                px10
            ))
        );
        assert_eq!(
            parse_length_unit("clamp(10px, 50%, 20px)"),
            Some(Length::Clamp(
                px10,
                LinearLength {
                    px: 0,
                    percent: 50,
                    em: 0,
                    rem: 0
                },
                LinearLength {
                    px: 20,
                    percent: 0,
                    em: 0,
                    rem: 0
                }
            ))
        );
        assert_eq!(parse_length_unit("min(10px)"), None);
        assert_eq!(parse_length_unit("min(10px, 20px, 30px)"), None);
        assert_eq!(parse_length_unit("clamp(10px, 20px)"), None);

        let sheet = StyleSheet::parse(
            "html { font-size: 14px } .box { font-size: 21px; width: 2em; min-width: min(10px, 2em); margin: 1rem; }",
        );
        let html_el = el("html", &[]);
        let html_style = compute_style(&html_el, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(html_style.font_scale, 2);
        assert_eq!(html_style.root_font_scale, 2);
        let box_el = el("div", &[("class", "box")]);
        let style = compute_style(&box_el, &[&html_el], &html_style, &sheet);
        assert_eq!(style.width, Some(Length::Px(42)));
        assert_eq!(style.margin.top, 14);
        assert_eq!(
            style.min_width,
            Some(Length::Min(
                LinearLength {
                    px: 10,
                    percent: 0,
                    em: 0,
                    rem: 0
                },
                LinearLength {
                    px: 42,
                    percent: 0,
                    em: 0,
                    rem: 0
                }
            ))
        );
    }

    #[test]
    fn parses_grid_template_areas_and_area_names() {
        let sheet = StyleSheet::parse(
            ".grid { display: grid; grid-template-columns: 100px 100px; grid-template-areas: \"head head\" \"nav main\"; } \
             .head { grid-area: head } .nav { grid-area: nav } .main { grid-area: main }",
        );
        let container = compute_style(
            &el("div", &[("class", "grid")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(container.grid_areas.rows(), 2);
        assert_eq!(container.grid_areas.cols(), 2);
        let head_hash = parse_grid_area_name("head").unwrap();
        assert_eq!(container.grid_areas.cell(0, 0), head_hash);
        assert_eq!(container.grid_areas.cell(0, 1), head_hash);
        assert_eq!(container.grid_areas.area_bounds(head_hash), Some((0, 0, 1, 2)));
        let nav_hash = parse_grid_area_name("nav").unwrap();
        assert_eq!(container.grid_areas.area_bounds(nav_hash), Some((1, 0, 1, 1)));
        assert_eq!(
            container.grid_areas.cell(1, 1),
            parse_grid_area_name("main").unwrap()
        );
        let item = compute_style(
            &el("div", &[("class", "head")]),
            &[],
            &ComputedStyle::initial(),
            &sheet,
        );
        assert_eq!(item.grid_area, head_hash);
        let bad = StyleSheet::parse(".g { grid-template-areas: \"a b\" \"a a\" }");
        let bad_style = compute_style(
            &el("div", &[("class", "g")]),
            &[],
            &ComputedStyle::initial(),
            &bad,
        );
        assert!(bad_style.grid_areas.is_empty());
    }

    #[test]
    fn parses_animation_shorthand_longhands_and_calc_times() {
        let sheet = StyleSheet::parse(
            ".wind { --je-time: 1.2; } \
             .wind.jawnos_effect_in { animation: jawnos_window_bounce_in calc(320ms * var(--je-time)) cubic-bezier(.2,.9,.25,1.2); } \
             .wind.jawnos_effect_travel { animation: jawnos_window_travel 300ms ease-in 50ms infinite alternate both paused; } \
             .wind.jawnos_effect_out { animation-name: jawnos_window_bounce_out; animation-duration: 190ms; animation-timing-function: cubic-bezier(.4,.05,.85,.4); } \
             .wind.none { animation: none; } \
             .wind.burst { animation: spin 160ms linear forwards; animation-duration: 150ms; animation-name: spin_burst; }",
        );
        let with_class = |name: &str| {
            compute_style(
                &el("div", &[("class", name)]),
                &[],
                &ComputedStyle::initial(),
                &sheet,
            )
        };
        let style = with_class("wind jawnos_effect_in");
        assert_eq!(style.animation_count, 1);
        let anim = style.animations[0];
        assert_eq!(anim.name.as_str(), "jawnos_window_bounce_in");
        assert_eq!(anim.duration_ms, 384, "calc(320ms * 1.2)");
        assert_eq!(anim.delay_ms, 0);
        assert_eq!(anim.timing, TimingFunction::CubicBezier(200, 900, 250, 1200));
        assert_eq!(anim.iterations_milli, 1000);
        assert_eq!(anim.fill, AnimationFill::None);

        let long = with_class("wind jawnos_effect_travel");
        let anim = long.animations[0];
        assert_eq!(anim.name.as_str(), "jawnos_window_travel");
        assert_eq!(anim.duration_ms, 300);
        assert_eq!(anim.delay_ms, 50);
        assert_eq!(anim.timing, TimingFunction::EaseIn);
        assert_eq!(anim.iterations_milli, -1);
        assert_eq!(anim.direction, AnimationDirection::Alternate);
        assert_eq!(anim.fill, AnimationFill::Both);
        assert_eq!(anim.play_state, AnimationPlayState::Paused);

        let out = with_class("wind jawnos_effect_out");
        let anim = out.animations[0];
        assert_eq!(anim.name.as_str(), "jawnos_window_bounce_out");
        assert_eq!(anim.duration_ms, 190);
        assert_eq!(anim.timing, TimingFunction::CubicBezier(400, 50, 850, 400));

        let none = with_class("wind none");
        assert_eq!(none.animation_count, 0);

        let burst = with_class("wind burst");
        let anim = burst.animations[0];
        assert_eq!(anim.name.as_str(), "spin_burst", "longhand overrides the shorthand slot");
        assert_eq!(anim.duration_ms, 150);
        assert_eq!(anim.fill, AnimationFill::Forwards);

        assert_eq!(parse_css_time_ms("0.7s"), Some(700));
        assert_eq!(parse_css_time_ms("calc(300ms * 1)"), Some(300));
        assert_eq!(parse_css_time_ms("calc(190ms / 2 + 30ms)"), Some(125));
        assert_eq!(parse_css_time_ms("2"), None, "a unitless number is not a time");
    }

    #[test]
    fn parses_transform_lists_and_origin() {
        let sheet = StyleSheet::parse(
            ".a { --je-bounce: 1.2; --je-travel: 1; --je-out-x: -120px; \
                  transform: translate(calc(var(--je-out-x) * .4 * var(--je-travel)), 10px) scale(calc(1 - .07 * var(--je-bounce)), calc(1 - .04 * var(--je-bounce))); \
                  transform-origin: 50% 60%; } \
             .b { transform: rotate(calc(-.4deg * 1.2)) scale(1) translateY(8px); transform-origin: 0 0; } \
             .c { transform: none; transform-origin: left top; }",
        );
        let style = compute_style(&el("div", &[("class", "a")]), &[], &ComputedStyle::initial(), &sheet);
        let ops = style.transform.ops();
        assert_eq!(ops.len(), 2);
        assert_eq!(ops[0], TransformOp::Translate { x: -48000, y: 10000 });
        assert_eq!(ops[1], TransformOp::Scale { x: 916, y: 952 });
        assert_eq!(style.transform_origin, (Length::Percent(50), Length::Percent(60)));
        assert!(!style.transform.is_translation_only());

        let b = compute_style(&el("div", &[("class", "b")]), &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(
            b.transform.ops(),
            &[
                TransformOp::Rotate(-480),
                TransformOp::Scale { x: 1000, y: 1000 },
                TransformOp::Translate { x: 0, y: 8000 }
            ]
        );
        assert_eq!(b.transform_origin, (Length::Px(0), Length::Px(0)));

        let c = compute_style(&el("div", &[("class", "c")]), &[], &ComputedStyle::initial(), &sheet);
        assert!(c.transform.is_identity());
        assert_eq!(c.transform_origin, (Length::Percent(0), Length::Percent(0)));
    }

    #[test]
    fn cursor_property_parses_keywords_urls_and_inherits() {
        assert_eq!(parse_cursor_value("pointer"), Some(Cursor::Pointer));
        assert_eq!(parse_cursor_value("POINTER"), Some(Cursor::Pointer));
        assert_eq!(
            parse_cursor_value("url('/cursors/sets/bold/32/pointer.png') 12 7, pointer"),
            Some(Cursor::Pointer)
        );
        assert_eq!(parse_cursor_value("url('/x.png')"), None);
        assert_eq!(parse_cursor_value("nonsense"), None);

        let sheet = StyleSheet::parse(
            "body { cursor: default; } \
             button { cursor: var(--the-pointer, pointer); } \
             .url { cursor: url('/c.png') 3 4, grab; } \
             .text { cursor: text; } .inh { cursor: inherit; } .auto { cursor: initial; }",
        );
        let root = el("body", &[]);
        let root_style = compute_style(&root, &[], &ComputedStyle::initial(), &sheet);
        assert_eq!(root_style.cursor, Cursor::Default);
        let button = compute_style(&el("button", &[]), &[&root], &root_style, &sheet);
        assert_eq!(button.cursor, Cursor::Pointer, "the var fallback is the keyword");
        let url = compute_style(&el("div", &[("class", "url")]), &[&root], &root_style, &sheet);
        assert_eq!(url.cursor, Cursor::Grab, "a url list falls through to its keyword");
        let text = compute_style(&el("div", &[("class", "text")]), &[&root], &root_style, &sheet);
        assert_eq!(text.cursor, Cursor::Text);
        let inherited = compute_style(&el("div", &[("class", "inh")]), &[&root], &text, &sheet);
        assert_eq!(inherited.cursor, Cursor::Text, "inherit takes the parent cursor back");
        let initial = compute_style(&el("div", &[("class", "auto")]), &[&root], &text, &sheet);
        assert_eq!(initial.cursor, Cursor::Auto);
        let child = compute_style(
            &el("span", &[]),
            &[&root, &el("div", &[("class", "text")])],
            &text,
            &sheet,
        );
        assert_eq!(child.cursor, Cursor::Text, "cursor inherits down the tree");
    }
}
