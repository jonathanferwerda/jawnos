//! A dependency-free CSS parser for the first jawn-web slice.
//!
//! Supported: rule sets with comma-separated selectors, descendant compounds
//! (`tag`, `*`, `.class`, `#id`), declarations and comments. At-rules,
//! pseudo-classes, attribute selectors and combinators beyond the descendant
//! space are ignored in this slice.

use crate::html::Element;

/// One `property: value` declaration.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Declaration {
    pub property: String,
    pub value: String,
}

/// What a selector needs from an element: tag, id and class names.
/// Implemented by the parsed HTML `Element` and the live DOM element.
pub trait SelectorTarget {
    fn tag_name(&self) -> &str;
    fn element_id(&self) -> Option<&str>;
    fn has_name_class(&self, class: &str) -> bool;
}

impl SelectorTarget for Element {
    fn tag_name(&self) -> &str {
        &self.tag
    }

    fn element_id(&self) -> Option<&str> {
        self.id()
    }

    fn has_name_class(&self, class: &str) -> bool {
        self.has_class(class)
    }
}

/// One compound selector: `tag#id.class1.class2` (each part optional).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CompoundSelector {
    pub tag: Option<String>,
    pub id: Option<String>,
    pub classes: Vec<String>,
}

impl CompoundSelector {
    /// Packed `(id, class, tag)` specificity, comparable as a number.
    pub fn specificity(&self) -> u32 {
        let ids = u32::from(self.id.is_some());
        let classes = self.classes.len() as u32;
        let tags = u32::from(self.tag.is_some());
        (ids << 20) | (classes << 10) | tags
    }

    pub fn matches<T: SelectorTarget + ?Sized>(&self, element: &T) -> bool {
        if let Some(tag) = &self.tag {
            if element.tag_name() != tag {
                return false;
            }
        }
        if let Some(id) = &self.id {
            if element.element_id() != Some(id.as_str()) {
                return false;
            }
        }
        for class in &self.classes {
            if !element.has_name_class(class) {
                return false;
            }
        }
        true
    }
}

/// A descendant selector: `ancestor descendant` compounds, rightmost last.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Selector {
    pub parts: Vec<CompoundSelector>,
}

impl Selector {
    pub fn parse(text: &str) -> Option<Selector> {
        let mut parts = Vec::new();
        for word in text.split_whitespace() {
            parts.push(parse_compound(word)?);
        }
        if parts.is_empty() {
            None
        } else {
            Some(Selector { parts })
        }
    }

    pub fn specificity(&self) -> u32 {
        self.parts.iter().map(|part| part.specificity()).sum()
    }

    /// True when the rightmost compound matches `element` and the preceding
    /// compounds match ancestors in order.
    pub fn matches<T: SelectorTarget + ?Sized>(&self, element: &T, ancestors: &[&T]) -> bool {
        let Some((last, rest)) = self.parts.split_last() else {
            return false;
        };
        if !last.matches(element) {
            return false;
        }
        if rest.is_empty() {
            return true;
        }
        let mut remaining = rest.len();
        for ancestor in ancestors.iter().rev() {
            if rest[remaining - 1].matches(*ancestor) {
                remaining -= 1;
                if remaining == 0 {
                    return true;
                }
            }
        }
        false
    }
}

/// One CSS rule: selectors and declarations.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Rule {
    pub selectors: Vec<Selector>,
    pub declarations: Vec<Declaration>,
}

/// A parsed stylesheet in source order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct StyleSheet {
    pub rules: Vec<Rule>,
}

impl StyleSheet {
    pub fn parse(css: &str) -> StyleSheet {
        let css = strip_comments(css);
        let bytes = css.as_bytes();
        let mut rules = Vec::new();
        let mut index = 0usize;
        while index < bytes.len() {
            while index < bytes.len() && bytes[index].is_ascii_whitespace() {
                index += 1;
            }
            if index >= bytes.len() {
                break;
            }
            let header_start = index;
            let mut parens = 0i32;
            let mut quote: Option<u8> = None;
            while index < bytes.len() {
                let byte = bytes[index];
                if let Some(q) = quote {
                    if byte == q {
                        quote = None;
                    }
                    index += 1;
                    continue;
                }
                if byte == b'"' || byte == b'\'' {
                    quote = Some(byte);
                } else if byte == b'(' {
                    parens += 1;
                } else if byte == b')' {
                    parens = (parens - 1).max(0);
                } else if parens == 0 && (byte == b'{' || byte == b';') {
                    break;
                }
                index += 1;
            }
            let header = css[header_start..index].trim().to_string();
            if index < bytes.len() && bytes[index] == b';' {
                index += 1;
                continue;
            }
            if index >= bytes.len() {
                break;
            }
            index += 1; // consume '{'
            let body_start = index;
            let mut depth = 1i32;
            let mut quote: Option<u8> = None;
            while index < bytes.len() && depth > 0 {
                let byte = bytes[index];
                if let Some(q) = quote {
                    if byte == q {
                        quote = None;
                    }
                    index += 1;
                    continue;
                }
                if byte == b'"' || byte == b'\'' {
                    quote = Some(byte);
                } else if byte == b'{' {
                    depth += 1;
                } else if byte == b'}' {
                    depth -= 1;
                    if depth == 0 {
                        break;
                    }
                }
                index += 1;
            }
            let body = css[body_start..index.min(css.len())].trim().to_string();
            if index < bytes.len() && bytes[index] == b'}' {
                index += 1;
            }
            if header.starts_with('@') {
                continue;
            }
            let selectors: Vec<Selector> = header
                .split(',')
                .filter_map(|part| Selector::parse(part.trim()))
                .collect();
            if selectors.is_empty() {
                continue;
            }
            let declarations = parse_declarations(&body);
            if declarations.is_empty() {
                continue;
            }
            rules.push(Rule {
                selectors,
                declarations,
            });
        }
        StyleSheet { rules }
    }
}

/// Parse a declaration block (`color: red; padding: 4px`) or an inline style.
pub fn parse_declarations(body: &str) -> Vec<Declaration> {
    let mut out = Vec::new();
    for part in split_top_level(body, b';') {
        let Some(colon) = part.find(':') else {
            continue;
        };
        let property = part[..colon].trim().to_ascii_lowercase();
        let mut value = part[colon + 1..].trim().to_string();
        if value.to_ascii_lowercase().ends_with("!important") {
            let keep = value.len().saturating_sub("!important".len());
            value = value[..keep].trim().to_string();
        }
        if property.is_empty() || value.is_empty() {
            continue;
        }
        out.push(Declaration { property, value });
    }
    out
}

fn split_top_level(input: &str, delimiter: u8) -> Vec<&str> {
    let bytes = input.as_bytes();
    let mut out = Vec::new();
    let mut start = 0usize;
    let mut index = 0usize;
    let mut parens = 0i32;
    let mut quote: Option<u8> = None;
    while index < bytes.len() {
        let byte = bytes[index];
        if let Some(q) = quote {
            if byte == q {
                quote = None;
            }
        } else if byte == b'"' || byte == b'\'' {
            quote = Some(byte);
        } else if byte == b'(' {
            parens += 1;
        } else if byte == b')' {
            parens = (parens - 1).max(0);
        } else if byte == delimiter && parens == 0 {
            out.push(&input[start..index]);
            start = index + 1;
        }
        index += 1;
    }
    if start <= input.len() {
        out.push(&input[start..]);
    }
    out
}

fn strip_comments(css: &str) -> String {
    let mut out = String::with_capacity(css.len());
    let mut rest = css;
    while let Some(start) = rest.find("/*") {
        out.push_str(&rest[..start]);
        let after = &rest[start + 2..];
        if let Some(end) = after.find("*/") {
            rest = &after[end + 2..];
        } else {
            rest = "";
            break;
        }
    }
    out.push_str(rest);
    out
}

fn parse_compound(word: &str) -> Option<CompoundSelector> {
    let bytes = word.as_bytes();
    let mut index = 0usize;
    let mut selector = CompoundSelector::default();
    let mut saw_tag = false;
    if index < bytes.len() && bytes[index] == b'*' {
        index += 1;
        saw_tag = true;
    } else if index < bytes.len() && (bytes[index].is_ascii_alphabetic() || bytes[index] == b'-')
    {
        let start = index;
        while index < bytes.len() && is_ident_byte(bytes[index]) {
            index += 1;
        }
        selector.tag = Some(word[start..index].to_ascii_lowercase());
        saw_tag = true;
    }
    let mut saw_part = saw_tag;
    while index < bytes.len() {
        let marker = bytes[index];
        if marker != b'.' && marker != b'#' {
            return None;
        }
        index += 1;
        let start = index;
        while index < bytes.len() && is_ident_byte(bytes[index]) {
            index += 1;
        }
        if start == index {
            return None;
        }
        let name = word[start..index].to_string();
        if marker == b'.' {
            selector.classes.push(name);
        } else {
            selector.id = Some(name);
        }
        saw_part = true;
    }
    if saw_part {
        Some(selector)
    } else {
        None
    }
}

fn is_ident_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_'
}

#[cfg(test)]
mod tests {
    use super::*;

    fn el(tag: &str, attrs: &[(&str, &str)]) -> Element {
        let mut element = Element::new(tag);
        element.attrs = attrs
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        element
    }

    #[test]
    fn parses_rules_comments_and_selectors() {
        let sheet = StyleSheet::parse(
            "/* core */ .box, #main { color: red; padding: 4px 8px; } p span { display: none }",
        );
        assert_eq!(sheet.rules.len(), 2);
        assert_eq!(sheet.rules[0].selectors.len(), 2);
        assert_eq!(sheet.rules[0].declarations.len(), 2);
        assert_eq!(sheet.rules[0].declarations[0].property, "color");
        assert_eq!(sheet.rules[0].declarations[1].value, "4px 8px");
        assert_eq!(sheet.rules[1].selectors[0].parts.len(), 2);
    }

    #[test]
    fn selector_matches_tag_class_id_and_descendant() {
        let selector = Selector::parse("div.box#main").unwrap();
        let element = el("div", &[("class", "box other"), ("id", "main")]);
        assert!(selector.matches(&element, &[]));

        let ancestor = el("section", &[("class", "wrap")]);
        let descendant = Selector::parse("section .box").unwrap();
        let target = el("div", &[("class", "box")]);
        assert!(descendant.matches(&target, &[&ancestor]));
        let wrong = Selector::parse("article .box").unwrap();
        assert!(!wrong.matches(&target, &[&ancestor]));
    }

    #[test]
    fn specificity_orders_id_class_and_tag() {
        let id = Selector::parse("#x").unwrap().specificity();
        let class = Selector::parse(".x").unwrap().specificity();
        let tag = Selector::parse("div").unwrap().specificity();
        assert!(id > class && class > tag);
    }

    #[test]
    fn parses_inline_declarations_and_important() {
        let declarations = parse_declarations("color: #fff; background: red !important; broken");
        assert_eq!(declarations.len(), 2);
        assert_eq!(declarations[1].value, "red");
    }

    #[test]
    fn ignores_at_rules_in_this_slice() {
        let sheet = StyleSheet::parse("@media screen { .x { color: red } } .y { color: blue }");
        assert_eq!(sheet.rules.len(), 1);
        assert!(sheet.rules[0].selectors[0].matches(&el("div", &[("class", "y")]), &[]));
    }
}
