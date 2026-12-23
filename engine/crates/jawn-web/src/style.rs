//! Computed style and the CSS cascade for the first jawn-web slice.
//!
//! The style model covers the properties layout needs first: `display`,
//! `color`, `background`/`background-color`, `font-size`, `text-align`,
//! `margin`/`padding`/`border` (shorthand and sides), `width` (pixels or a
//! percentage of the containing block), `min-width`/`max-width` and `height`.
//! Inheritance covers `color`, `font-size` (as a text scale) and `text-align`.

use jawn_ui::{Color, TextAlign, GLYPH_HEIGHT};

use crate::css::{parse_declarations, Declaration, StyleSheet};
use crate::html::Element;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Display {
    Block,
    Inline,
    None,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Edges {
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
    pub left: i32,
}

/// A CSS length as declared: pixels or a percentage of the containing block's
/// content width.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Length {
    Px(i32),
    Percent(i32),
}

/// The resolved style for one element.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ComputedStyle {
    pub display: Display,
    pub color: Color,
    pub background: Option<Color>,
    /// Text scale for `jawn-ui`'s 7px bitmap font (font-size / 7, at least 1).
    pub font_scale: i32,
    pub text_align: TextAlign,
    pub margin: Edges,
    pub padding: Edges,
    /// Border widths on the four sides, inside margin, outside padding.
    pub border: Edges,
    /// Border colour; `None` paints the text `color` (CSS currentcolor).
    pub border_color: Option<Color>,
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
            font_scale: 1,
            text_align: TextAlign::Left,
            margin: Edges::default(),
            padding: Edges::default(),
            border: Edges::default(),
            border_color: None,
            margin_left_auto: false,
            margin_right_auto: false,
            width: None,
            min_width: None,
            max_width: None,
            height: None,
        }
    }

    /// UA defaults for one element, inheriting color, font scale and alignment.
    pub fn for_tag(tag: &str, inherited: &ComputedStyle) -> ComputedStyle {
        ComputedStyle {
            display: default_display(tag),
            color: inherited.color,
            background: None,
            font_scale: inherited.font_scale,
            text_align: inherited.text_align,
            margin: Edges::default(),
            padding: Edges::default(),
            border: Edges::default(),
            border_color: None,
            margin_left_auto: false,
            margin_right_auto: false,
            width: None,
            min_width: None,
            max_width: None,
            height: None,
        }
    }
}

/// Resolve the cascade for one element: UA defaults, matching sheet rules by
/// specificity/source order, then the inline `style` attribute.
pub fn compute_style(
    element: &Element,
    ancestors: &[&Element],
    parent: &ComputedStyle,
    sheet: &StyleSheet,
) -> ComputedStyle {
    let mut style = ComputedStyle::for_tag(&element.tag, parent);
    let mut matched: Vec<(u32, usize, &Declaration)> = Vec::new();
    for (order, rule) in sheet.rules.iter().enumerate() {
        let mut specificity: Option<u32> = None;
        for selector in &rule.selectors {
            if selector.matches(element, ancestors) {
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
    for (_, _, declaration) in matched {
        apply_declaration(&mut style, declaration);
    }
    if let Some(inline) = element.attr("style") {
        for declaration in parse_declarations(inline) {
            apply_declaration(&mut style, &declaration);
        }
    }
    style
}

fn apply_declaration(style: &mut ComputedStyle, declaration: &Declaration) {
    let property = declaration.property.as_str();
    let value = declaration.value.trim();
    match property {
        "display" => match value.to_ascii_lowercase().as_str() {
            "block" => style.display = Display::Block,
            "inline" | "inline-block" => style.display = Display::Inline,
            "none" => style.display = Display::None,
            _ => {}
        },
        "color" => {
            if let Some(color) = parse_color(value) {
                style.color = color;
            }
        }
        "background" | "background-color" => {
            if let Some(color) = parse_color(value) {
                style.background = Some(color);
            }
        }
        "font-size" => {
            if let Some(px) = parse_length(value) {
                style.font_scale = (px / GLYPH_HEIGHT).max(1);
            }
        }
        "text-align" => match value.to_ascii_lowercase().as_str() {
            "left" | "start" => style.text_align = TextAlign::Left,
            "center" => style.text_align = TextAlign::Center,
            "right" | "end" => style.text_align = TextAlign::Right,
            _ => {}
        },
        "margin" => {
            if let Some((edges, left_auto, right_auto)) = parse_margin(value) {
                style.margin = edges;
                style.margin_left_auto = left_auto;
                style.margin_right_auto = right_auto;
            }
        }
        "padding" => {
            if let Some(edges) = parse_edges(value) {
                style.padding = edges;
            }
        }
        "margin-top" => {
            if let Some(px) = parse_length(value) {
                style.margin.top = px;
            }
        }
        "margin-right" => {
            if value.eq_ignore_ascii_case("auto") {
                style.margin.right = 0;
                style.margin_right_auto = true;
            } else if let Some(px) = parse_length(value) {
                style.margin.right = px;
                style.margin_right_auto = false;
            }
        }
        "margin-bottom" => {
            if let Some(px) = parse_length(value) {
                style.margin.bottom = px;
            }
        }
        "margin-left" => {
            if value.eq_ignore_ascii_case("auto") {
                style.margin.left = 0;
                style.margin_left_auto = true;
            } else if let Some(px) = parse_length(value) {
                style.margin.left = px;
                style.margin_left_auto = false;
            }
        }
        "padding-top" => {
            if let Some(px) = parse_length(value) {
                style.padding.top = px;
            }
        }
        "padding-right" => {
            if let Some(px) = parse_length(value) {
                style.padding.right = px;
            }
        }
        "padding-bottom" => {
            if let Some(px) = parse_length(value) {
                style.padding.bottom = px;
            }
        }
        "padding-left" => {
            if let Some(px) = parse_length(value) {
                style.padding.left = px;
            }
        }
        "width" => {
            if let Some(length) = parse_length_unit(value) {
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
            if let Some(px) = parse_length(value) {
                style.height = Some(px.max(0));
            }
        }
        "border" => {
            if let Some((width, color)) = parse_border(value) {
                style.border = Edges {
                    top: width,
                    right: width,
                    bottom: width,
                    left: width,
                };
                if color.is_some() {
                    style.border_color = color;
                }
            }
        }
        "border-top" => apply_border_side(&mut style.border.top, &mut style.border_color, value),
        "border-right" => {
            apply_border_side(&mut style.border.right, &mut style.border_color, value)
        }
        "border-bottom" => {
            apply_border_side(&mut style.border.bottom, &mut style.border_color, value)
        }
        "border-left" => {
            apply_border_side(&mut style.border.left, &mut style.border_color, value)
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
        _ => {}
    }
}

fn default_display(tag: &str) -> Display {
    match tag {
        "head" | "style" | "script" | "meta" | "link" | "title" | "base" | "noscript"
        | "template" => Display::None,
        "html" | "body" | "div" | "p" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "ul"
        | "ol" | "li" | "section" | "article" | "header" | "footer" | "main" | "nav"
        | "aside" | "form" | "table" | "thead" | "tbody" | "tfoot" | "tr" | "td" | "th"
        | "pre" | "blockquote" | "figure" | "figcaption" | "dl" | "dt" | "dd" | "hr" => {
            Display::Block
        }
        _ => Display::Inline,
    }
}

/// Parse a CSS colour: named colours, `#rgb[a]`/`#rrggbb[aa]` and `rgb[a]()`.
pub fn parse_color(value: &str) -> Option<Color> {
    let value = value.trim();
    let lower = value.to_ascii_lowercase();
    let named = match lower.as_str() {
        "transparent" => Some(Color::TRANSPARENT),
        "black" => Some(Color::BLACK),
        "white" => Some(Color::WHITE),
        "red" => Some(Color::RED),
        "green" => Some(Color::rgba(0, 128, 0, 255)),
        "lime" => Some(Color::rgba(0, 255, 0, 255)),
        "blue" => Some(Color::rgba(0, 0, 255, 255)),
        "yellow" => Some(Color::rgba(255, 255, 0, 255)),
        "gray" | "grey" => Some(Color::rgba(128, 128, 128, 255)),
        "silver" => Some(Color::rgba(192, 192, 192, 255)),
        "purple" => Some(Color::rgba(128, 0, 128, 255)),
        "orange" => Some(Color::rgba(255, 165, 0, 255)),
        "navy" => Some(Color::rgba(0, 0, 128, 255)),
        "teal" => Some(Color::rgba(0, 128, 128, 255)),
        "aqua" => Some(Color::rgba(0, 255, 255, 255)),
        "fuchsia" | "magenta" => Some(Color::rgba(255, 0, 255, 255)),
        "maroon" => Some(Color::rgba(128, 0, 0, 255)),
        "olive" => Some(Color::rgba(128, 128, 0, 255)),
        _ => None,
    };
    if named.is_some() {
        return named;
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
        if name != "rgb" && name != "rgba" {
            return None;
        }
        let inner = value[open + 1..].strip_suffix(')')?;
        let parts: Vec<&str> = inner
            .split(|ch: char| ch == ',' || ch.is_ascii_whitespace())
            .filter(|part| !part.is_empty())
            .collect();
        if parts.len() < 3 {
            return None;
        }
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
        let a = if parts.len() >= 4 {
            if let Some(percent) = parts[3].strip_suffix('%') {
                let value = percent.trim().parse::<f32>().ok()?;
                ((value * 255.0) / 100.0).round().clamp(0.0, 255.0) as u8
            } else {
                let value = parts[3].trim().parse::<f32>().ok()?;
                (value * 255.0).round().clamp(0.0, 255.0) as u8
            }
        } else {
            255
        };
        return Some(Color::rgba(r, g, b, a));
    }
    None
}

/// Parse a `border`/`border-<side>` value: a width (`0`, `4px`, or `none`),
/// optional style keywords and an optional colour. Returns the width and the
/// colour when the value names a width or `none`.
fn parse_border(value: &str) -> Option<(i32, Option<Color>)> {
    let mut width: Option<i32> = None;
    let mut color: Option<Color> = None;
    for token in value.split_whitespace() {
        let lower = token.to_ascii_lowercase();
        if lower == "none" || lower == "hidden" {
            width = Some(0);
        } else if let Some(px) = parse_length(token) {
            width = Some(px.max(0));
        } else if let Some(parsed) = parse_color(token) {
            color = Some(parsed);
        }
    }
    Some((width?, color))
}

fn apply_border_side(side: &mut i32, border_color: &mut Option<Color>, value: &str) {
    if let Some((width, color)) = parse_border(value) {
        *side = width;
        if color.is_some() {
            *border_color = color;
        }
    }
}

/// Parse a CSS length in pixels (`0`, `12px`, `-2px`) or a percentage of the
/// containing block (`50%`); other units are ignored.
pub fn parse_length_unit(value: &str) -> Option<Length> {
    let value = value.trim();
    if let Some(percent) = value.strip_suffix('%') {
        let digits = percent.trim_start_matches('-');
        if !digits.is_empty() && digits.bytes().all(|byte| byte.is_ascii_digit()) {
            return percent.parse::<i32>().ok().map(|pct| Length::Percent(pct.max(0)));
        }
        return None;
    }
    parse_length(value).map(|px| Length::Px(px.max(0)))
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

/// Parse a `margin` shorthand; `auto` sides become 0 and the horizontal
/// centring flags are set for `left`/`right`.
fn parse_margin(value: &str) -> Option<(Edges, bool, bool)> {
    let tokens: Vec<&str> = value.split_whitespace().collect();
    let is_auto = |token: &str| token.eq_ignore_ascii_case("auto");
    let edge = |token: &str| -> Option<i32> {
        if is_auto(token) {
            Some(0)
        } else {
            parse_length(token)
        }
    };
    let (top, right, bottom, left) = match tokens.as_slice() {
        [all] => (*all, *all, *all, *all),
        [vertical, horizontal] => (*vertical, *horizontal, *vertical, *horizontal),
        [top, horizontal, bottom] => (*top, *horizontal, *bottom, *horizontal),
        [top, right, bottom, left] => (*top, *right, *bottom, *left),
        _ => return None,
    };
    let edges = Edges {
        top: edge(top)?,
        right: edge(right)?,
        bottom: edge(bottom)?,
        left: edge(left)?,
    };
    Some((edges, is_auto(left), is_auto(right)))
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
    use crate::html::Element;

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
    }
}
