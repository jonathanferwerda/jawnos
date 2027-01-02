//! A dependency-free CSS parser for the first jawn-web slices.
//!
//! Supported: rule sets with comma-separated selectors, compounds (`tag`,
//! `*`, `.class`, `#id`, `[attr]` / `[attr=value]` / `~=`, `^=`, `$=`, `*=`, and
//! the pseudo-classes `:checked`, `:disabled`, `:first-child`, `:last-child`,
//! `:only-child`, `:root`, `:*-of-type`, `:nth-child`/`:nth-last-child`/
//! `:nth-of-type`/`:nth-last-of-type` (`an+b`), `:empty`, `:focus`,
//! `:valid`/`:invalid`, `:not(<compound>)` and `:is()`/`:where()` selector
//! lists), descendant, child (`>`),
//! adjacent-sibling (`+`) and general-sibling (`~`) combinators, declarations
//! and comments. `@media` rules (media type, `min-width`/`max-width`) parse
//! and filter by viewport; other at-rules are ignored. `Selector::matches`
//! handles descendant, child and attribute/state pseudo-classes with the
//! parser tree's ancestor chain; the live DOM (`Dom::query_selector`,
//! `Dom::matches`) resolves sibling combinators, sibling pseudo-classes, live
//! form state and focus.

use std::collections::BTreeMap;

use jawn_web_text::html::{Element, Node as HtmlNode};

/// One `property: value` declaration.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Declaration {
    pub property: String,
    pub value: String,
    /// Whether the source value ended with `!important`.
    pub important: bool,
}

/// What a selector needs from an element: tag, id, classes, attributes and
/// pseudo-class state. Implemented by the parsed HTML `Element` and the live
/// DOM target wrapper.
pub trait SelectorTarget {
    fn tag_name(&self) -> &str;
    fn element_id(&self) -> Option<&str>;
    fn has_name_class(&self, class: &str) -> bool;
    fn attribute(&self, name: &str) -> Option<&str>;

    /// `:checked`: a checked checkbox/radio or a selected option.
    fn is_checked(&self) -> bool {
        false
    }

    /// `:disabled`: a disabled control (or inside a disabled fieldset).
    fn is_disabled(&self) -> bool {
        false
    }

    /// `:first-child` / `:last-child`.
    fn is_first_child(&self) -> bool {
        false
    }

    fn is_last_child(&self) -> bool {
        false
    }

    /// `:empty`: no element or text children.
    fn is_empty(&self) -> bool {
        false
    }

    /// `:focus`: the active element.
    fn is_focused(&self) -> bool {
        false
    }

    /// `:focus-within`: this element or one of its descendants has focus.
    fn is_focus_within(&self) -> bool {
        self.is_focused()
    }

    /// `:focus-visible`: focus that should show an indicator.
    fn is_focus_visible(&self) -> bool {
        self.is_focused()
    }

    /// `:placeholder-shown`: an empty text field showing its placeholder.
    fn is_placeholder_shown(&self) -> bool {
        false
    }

    /// `:has(<compound>)`: a descendant (or direct child) matches `compound`.
    fn has_descendant_matching(&self, _compound: &CompoundSelector, _direct_child: bool) -> bool {
        false
    }

    /// `:has(+ <compound>)` / `:has(~ <compound>)`: a following sibling (the
    /// next one, or any following when `following` is true) matches `compound`.
    fn has_sibling_matching(&self, _compound: &CompoundSelector, _following: bool) -> bool {
        false
    }

    /// `:valid` / `:invalid`: `Some(true)`/`Some(false)` for a validated
    /// control or form, `None` when constraint validation does not apply.
    fn validity(&self) -> Option<bool> {
        None
    }

    /// `:lang()`: the nearest `lang` attribute value for this element.
    fn language(&self) -> Option<String> {
        None
    }

    /// `:required`: an input, select or textarea with the `required` attribute.
    fn is_required(&self) -> bool {
        false
    }

    /// `:optional`: an input, select or textarea without `required`.
    fn is_optional(&self) -> bool {
        false
    }

    /// `:read-write`: an editable control or a `contenteditable` element.
    fn is_read_write(&self) -> bool {
        false
    }

    /// `:enabled`: a form control that is not disabled.
    fn is_enabled(&self) -> bool {
        false
    }

    /// `:in-range` / `:out-of-range`: `Some(true)` in range, `Some(false)` out
    /// of range, `None` when the control has no `min`/`max` range.
    fn range_status(&self) -> Option<bool> {
        None
    }

    /// `:root`: the document or tree root element.
    fn is_root(&self) -> bool {
        false
    }

    /// `:nth-child` / `:nth-last-child`: the 1-based position among element
    /// siblings and the element-sibling count.
    fn child_position(&self) -> Option<(usize, usize)> {
        None
    }

    /// `:*-of-type`: the 1-based position among same-tag element siblings and
    /// the same-tag sibling count.
    fn type_position(&self) -> Option<(usize, usize)> {
        None
    }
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

    fn attribute(&self, name: &str) -> Option<&str> {
        self.attr(name)
    }

    fn language(&self) -> Option<String> {
        self.attr("lang").map(str::to_string)
    }

    fn is_checked(&self) -> bool {
        self.attr("checked").is_some()
            || (self.tag == "option" && self.attr("selected").is_some())
    }

    fn is_disabled(&self) -> bool {
        self.attr("disabled").is_some()
    }

    fn is_empty(&self) -> bool {
        self.children.is_empty()
    }

    fn is_required(&self) -> bool {
        matches!(self.tag.as_str(), "input" | "select" | "textarea")
            && self.attr("required").is_some()
    }

    fn is_optional(&self) -> bool {
        matches!(self.tag.as_str(), "input" | "select" | "textarea")
            && self.attr("required").is_none()
    }

    fn is_read_write(&self) -> bool {
        (matches!(self.tag.as_str(), "input" | "textarea")
            && self.attr("readonly").is_none()
            && self.attr("disabled").is_none())
            || self
                .attr("contenteditable")
                .map_or(false, |value| !value.eq_ignore_ascii_case("false"))
    }

    fn is_enabled(&self) -> bool {
        matches!(
            self.tag.as_str(),
            "input" | "button" | "select" | "textarea" | "option" | "optgroup" | "fieldset"
        ) && self.attr("disabled").is_none()
    }

    fn range_status(&self) -> Option<bool> {
        if self.tag != "input" {
            return None;
        }
        let kind = self.attr("type").unwrap_or("text").to_ascii_lowercase();
        let value = self.attr("value").unwrap_or("").to_string();
        let checked = self.attr("checked").is_some();
        crate::forms::control_range_status(&self.tag, &kind, &value, checked, |name| {
            self.attr(name).map(|value| value.to_string())
        })
    }

    fn is_placeholder_shown(&self) -> bool {
        match self.tag.as_str() {
            "input" => {
                self.attr("placeholder").is_some()
                    && self.attr("value").map_or(true, |value| value.is_empty())
            }
            "textarea" => {
                self.attr("placeholder").is_some() && self.text_content().is_empty()
            }
            _ => false,
        }
    }
}

/// How an attribute selector compares the attribute value.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AttributeOperator {
    Exists,
    Equals,
    Includes,
    Prefix,
    Suffix,
    Substring,
}

/// One `[name]` / `[name=value]` attribute selector.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AttributeSelector {
    pub name: String,
    pub operator: AttributeOperator,
    pub value: Option<String>,
    /// The `i` flag: ASCII case-insensitive value comparison.
    pub case_insensitive: bool,
}

impl AttributeSelector {
    pub fn matches<T: SelectorTarget + ?Sized>(&self, element: &T) -> bool {
        let Some(actual) = element.attribute(&self.name) else {
            return false;
        };
        let Some(expected) = &self.value else {
            return true;
        };
        let (actual_cmp, expected_cmp): (String, String) = if self.case_insensitive {
            (actual.to_ascii_lowercase(), expected.to_ascii_lowercase())
        } else {
            (actual.to_string(), expected.clone())
        };
        let (actual, expected) = (actual_cmp.as_str(), expected_cmp.as_str());
        match self.operator {
            AttributeOperator::Exists => true,
            AttributeOperator::Equals => actual == expected,
            AttributeOperator::Includes => {
                !expected.is_empty()
                    && actual.split_whitespace().any(|part| part == expected)
            }
            AttributeOperator::Prefix => actual.starts_with(expected),
            AttributeOperator::Suffix => actual.ends_with(expected),
            AttributeOperator::Substring => {
                !expected.is_empty() && actual.contains(expected)
            }
        }
    }
}

/// One `an+b` microsyntax term, e.g. `odd`, `even`, `2n+1` or `-n+3`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct AnPlusB {
    pub a: i32,
    pub b: i32,
}

impl AnPlusB {
    /// Parse the `an+b` microsyntax (whitespace ignored, case-insensitive).
    pub fn parse(text: &str) -> Option<AnPlusB> {
        let raw: String = text.chars().filter(|ch| !ch.is_whitespace()).collect();
        let normalized = raw.to_ascii_lowercase();
        if normalized.is_empty() {
            return None;
        }
        if normalized == "odd" {
            return Some(AnPlusB { a: 2, b: 1 });
        }
        if normalized == "even" {
            return Some(AnPlusB { a: 2, b: 0 });
        }
        if let Some(index) = normalized.find('n') {
            let a_part = &normalized[..index];
            let b_part = &normalized[index + 1..];
            let a = match a_part {
                "" | "+" => 1,
                "-" => -1,
                other => other.parse::<i32>().ok()?,
            };
            let b = if b_part.is_empty() {
                0
            } else {
                if !b_part.starts_with('+') && !b_part.starts_with('-') {
                    return None;
                }
                b_part.parse::<i32>().ok()?
            };
            Some(AnPlusB { a, b })
        } else {
            let b = normalized.parse::<i32>().ok()?;
            Some(AnPlusB { a: 0, b })
        }
    }

    /// True when a 1-based index matches `a*n + b` for some integer n >= 0.
    pub fn matches(&self, index: usize) -> bool {
        let index = index as i32;
        if self.a == 0 {
            return index == self.b;
        }
        let diff = index - self.b;
        diff % self.a == 0 && diff / self.a >= 0
    }
}

/// The combinator of a `:has()` relative selector.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HasCombinator {
    Descendant,
    Child,
    NextSibling,
    SubsequentSibling,
}

/// One pseudo-class selector such as `:checked` or `:not(.hidden)`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PseudoClass {
    Checked,
    Disabled,
    Enabled,
    Required,
    Optional,
    ReadOnly,
    ReadWrite,
    InRange,
    OutOfRange,
    FirstChild,
    LastChild,
    Root,
    OnlyChild,
    FirstOfType,
    LastOfType,
    OnlyOfType,
    NthChild(AnPlusB),
    NthLastChild(AnPlusB),
    NthOfType(AnPlusB),
    NthLastOfType(AnPlusB),
    Empty,
    Focus,
    FocusWithin,
    FocusVisible,
    PlaceholderShown,
    Valid,
    Invalid,
    Not(Box<CompoundSelector>),
    Is(Vec<CompoundSelector>),
    Where(Vec<CompoundSelector>),
    Has {
        combinator: HasCombinator,
        selectors: Vec<CompoundSelector>,
    },
    Lang(Vec<String>),
}

impl PseudoClass {
    pub fn matches<T: SelectorTarget + ?Sized>(&self, element: &T) -> bool {
        match self {
            PseudoClass::Checked => element.is_checked(),
            PseudoClass::Disabled => element.is_disabled(),
            PseudoClass::FirstChild => element.is_first_child(),
            PseudoClass::LastChild => element.is_last_child(),
            PseudoClass::Root => element.is_root(),
            PseudoClass::OnlyChild => element
                .child_position()
                .map_or(false, |(index, count)| index == 1 && count == 1),
            PseudoClass::FirstOfType => element
                .type_position()
                .map_or(false, |(index, _)| index == 1),
            PseudoClass::LastOfType => element
                .type_position()
                .map_or(false, |(index, count)| index == count),
            PseudoClass::OnlyOfType => element
                .type_position()
                .map_or(false, |(index, count)| index == 1 && count == 1),
            PseudoClass::NthChild(nth) => element
                .child_position()
                .map_or(false, |(index, _)| nth.matches(index)),
            PseudoClass::NthLastChild(nth) => element
                .child_position()
                .map_or(false, |(index, count)| nth.matches(count - index + 1)),
            PseudoClass::NthOfType(nth) => element
                .type_position()
                .map_or(false, |(index, _)| nth.matches(index)),
            PseudoClass::NthLastOfType(nth) => element
                .type_position()
                .map_or(false, |(index, count)| nth.matches(count - index + 1)),
            PseudoClass::Empty => element.is_empty(),
            PseudoClass::Focus => element.is_focused(),
            PseudoClass::FocusWithin => element.is_focus_within(),
            PseudoClass::FocusVisible => element.is_focus_visible(),
            PseudoClass::PlaceholderShown => element.is_placeholder_shown(),
            PseudoClass::Valid => element.validity() == Some(true),
            PseudoClass::Invalid => element.validity() == Some(false),
            PseudoClass::Required => element.is_required(),
            PseudoClass::Optional => element.is_optional(),
            PseudoClass::ReadOnly => !element.is_read_write(),
            PseudoClass::ReadWrite => element.is_read_write(),
            PseudoClass::Enabled => element.is_enabled(),
            PseudoClass::InRange => element.range_status() == Some(true),
            PseudoClass::OutOfRange => element.range_status() == Some(false),
            PseudoClass::Not(inner) => !inner.matches(element),
            PseudoClass::Is(list) | PseudoClass::Where(list) => {
                list.iter().any(|compound| compound.matches(element))
            }
            PseudoClass::Has { combinator, selectors } => selectors.iter().any(|compound| {
                match combinator {
                    HasCombinator::Descendant => element.has_descendant_matching(compound, false),
                    HasCombinator::Child => element.has_descendant_matching(compound, true),
                    HasCombinator::NextSibling => element.has_sibling_matching(compound, false),
                    HasCombinator::SubsequentSibling => element.has_sibling_matching(compound, true),
                }
            }),
            PseudoClass::Lang(languages) => element.language().map_or(false, |tag| {
                let lower = tag.trim().to_ascii_lowercase();
                languages
                    .iter()
                    .any(|want| lower == *want || lower.starts_with(&format!("{want}-")))
            }),
        }
    }

    fn specificity(&self) -> u32 {
        match self {
            PseudoClass::Not(inner) => inner.specificity(),
            PseudoClass::Is(list) => list
                .iter()
                .map(CompoundSelector::specificity)
                .max()
                .unwrap_or(0),
            PseudoClass::Has { selectors, .. } => selectors
                .iter()
                .map(CompoundSelector::specificity)
                .max()
                .unwrap_or(0),
            PseudoClass::Where(_) => 0,
            _ => 1 << 10,
        }
    }
}

/// One compound selector: `tag#id.class1.class2[attr=value]:checked`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CompoundSelector {
    pub tag: Option<String>,
    pub id: Option<String>,
    pub classes: Vec<String>,
    pub attributes: Vec<AttributeSelector>,
    pub pseudos: Vec<PseudoClass>,
}

impl CompoundSelector {
    /// Packed `(id, class, tag)` specificity, comparable as a number.
    pub fn specificity(&self) -> u32 {
        let mut ids = u32::from(self.id.is_some());
        let mut classes = (self.classes.len() + self.attributes.len()) as u32;
        let mut tags = u32::from(self.tag.is_some());
        for pseudo in &self.pseudos {
            let value = pseudo.specificity();
            ids += value >> 20;
            classes += (value >> 10) & 0x3ff;
            tags += value & 0x3ff;
        }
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
        for attribute in &self.attributes {
            if !attribute.matches(element) {
                return false;
            }
        }
        for pseudo in &self.pseudos {
            if !pseudo.matches(element) {
                return false;
            }
        }
        true
    }
}

/// How the compound on the left relates to the one on the right.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Combinator {
    Descendant,
    Child,
    AdjacentSibling,
    GeneralSibling,
}

/// A selector: compounds rightmost-last with a combinator between each pair.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Selector {
    pub parts: Vec<CompoundSelector>,
    /// `combinators[i]` relates `parts[i]` to `parts[i + 1]`.
    pub combinators: Vec<Combinator>,
    /// Generated-content pseudo-element (`::before` / `::after`).
    pub pseudo: Option<PseudoElement>,
}

/// A generated-content pseudo-element.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PseudoElement {
    Before,
    After,
}

impl Selector {
    pub fn parse(text: &str) -> Option<Selector> {
        let trimmed = text.trim();
        let lower = trimmed.to_ascii_lowercase();
        let (base, pseudo) = if lower.ends_with("::before") {
            (&trimmed[..trimmed.len() - "::before".len()], Some(PseudoElement::Before))
        } else if lower.ends_with("::after") {
            (&trimmed[..trimmed.len() - "::after".len()], Some(PseudoElement::After))
        } else if lower.ends_with(":before") {
            (&trimmed[..trimmed.len() - ":before".len()], Some(PseudoElement::Before))
        } else if lower.ends_with(":after") {
            (&trimmed[..trimmed.len() - ":after".len()], Some(PseudoElement::After))
        } else {
            (trimmed, None)
        };
        let pieces = split_selector(base)?;
        let mut parts = Vec::new();
        let mut combinators: Vec<Combinator> = Vec::new();
        let mut expect_compound = true;
        for piece in pieces {
            match piece {
                SelectorPiece::Compound(word) => {
                    if !expect_compound {
                        combinators.push(Combinator::Descendant);
                    }
                    parts.push(parse_compound(&word)?);
                    expect_compound = false;
                }
                SelectorPiece::Combinator(combinator) => {
                    if expect_compound {
                        return None;
                    }
                    combinators.push(combinator);
                    expect_compound = true;
                }
            }
        }
        if parts.is_empty() || expect_compound || combinators.len() != parts.len() - 1 {
            return None;
        }
        Some(Selector {
            parts,
            combinators,
            pseudo,
        })
    }

    pub fn specificity(&self) -> u32 {
        self.parts.iter().map(|part| part.specificity()).sum()
    }

    /// True when the rightmost compound matches `element` and the preceding
    /// compounds match `ancestors` (root to parent). Child and descendant
    /// combinators resolve here; sibling combinators need the live DOM and
    /// return false on a bare ancestor chain.
    pub fn matches<T: SelectorTarget + ?Sized>(&self, element: &T, ancestors: &[&T]) -> bool {
        if self.pseudo.is_some() {
            return false;
        }
        if self.parts.is_empty() || self.combinators.len() + 1 != self.parts.len() {
            return false;
        }
        self.match_part(self.parts.len() - 1, element, ancestors)
    }

    fn match_part<T: SelectorTarget + ?Sized>(
        &self,
        index: usize,
        element: &T,
        ancestors: &[&T],
    ) -> bool {
        if !self.parts[index].matches(element) {
            return false;
        }
        if index == 0 {
            return true;
        }
        match self.combinators[index - 1] {
            Combinator::Child => {
                let Some((parent, above)) = ancestors.split_last() else {
                    return false;
                };
                self.match_part(index - 1, *parent, above)
            }
            Combinator::Descendant => {
                for candidate_index in (0..ancestors.len()).rev() {
                    let candidate = ancestors[candidate_index];
                    if self.match_part(index - 1, candidate, &ancestors[..candidate_index]) {
                        return true;
                    }
                }
                false
            }
            Combinator::AdjacentSibling | Combinator::GeneralSibling => false,
        }
    }

    /// True when the selector matches `element` in a parsed tree, with
    /// `ancestors` ordered root to parent. Unlike [`Selector::matches`] this
    /// resolves sibling combinators and sibling pseudo-classes from the
    /// ancestor's children list, so the stylesheet cascade sees them too.
    pub fn matches_tree(&self, element: &Element, ancestors: &[&Element]) -> bool {
        if self.pseudo.is_some() {
            return false;
        }
        self.matches_tree_for(element, ancestors)
    }

    /// True when a `::before`/`::after` selector matches its owning element.
    pub fn matches_tree_pseudo(
        &self,
        element: &Element,
        ancestors: &[&Element],
        pseudo: PseudoElement,
    ) -> bool {
        self.pseudo == Some(pseudo) && self.matches_tree_for(element, ancestors)
    }

    fn matches_tree_for(&self, element: &Element, ancestors: &[&Element]) -> bool {
        if self.parts.is_empty() || self.combinators.len() + 1 != self.parts.len() {
            return false;
        }
        self.match_tree_part(self.parts.len() - 1, element, ancestors)
    }

    fn match_tree_part(
        &self,
        index: usize,
        element: &Element,
        ancestors: &[&Element],
    ) -> bool {
        let target = ElementTreeTarget {
            element,
            ancestors,
        };
        if !self.parts[index].matches(&target) {
            return false;
        }
        if index == 0 {
            return true;
        }
        match self.combinators[index - 1] {
            Combinator::Child => {
                let Some((parent, above)) = ancestors.split_last() else {
                    return false;
                };
                self.match_tree_part(index - 1, *parent, above)
            }
            Combinator::Descendant => {
                for candidate_index in (0..ancestors.len()).rev() {
                    let candidate = ancestors[candidate_index];
                    if self.match_tree_part(index - 1, candidate, &ancestors[..candidate_index]) {
                        return true;
                    }
                }
                false
            }
            Combinator::AdjacentSibling => {
                let Some(previous) = previous_element_sibling(element, ancestors) else {
                    return false;
                };
                self.match_tree_part(index - 1, previous, ancestors)
            }
            Combinator::GeneralSibling => {
                let mut previous = previous_element_sibling(element, ancestors);
                while let Some(sibling) = previous {
                    if self.match_tree_part(index - 1, sibling, ancestors) {
                        return true;
                    }
                    previous = previous_element_sibling(sibling, ancestors);
                }
                false
            }
        }
    }
}

/// A parsed HTML element viewed through `SelectorTarget` with its tree
/// context: ancestors and their children give sibling pseudo-classes.
struct ElementTreeTarget<'a> {
    element: &'a Element,
    ancestors: &'a [&'a Element],
}

impl SelectorTarget for ElementTreeTarget<'_> {
    fn tag_name(&self) -> &str {
        &self.element.tag
    }

    fn element_id(&self) -> Option<&str> {
        self.element.id()
    }

    fn has_name_class(&self, class: &str) -> bool {
        self.element.has_class(class)
    }

    fn attribute(&self, name: &str) -> Option<&str> {
        self.element.attr(name)
    }

    fn is_focused(&self) -> bool {
        self.element.attr("data-jawnos-live-focus").is_some()
    }

    fn is_focus_within(&self) -> bool {
        self.is_focused()
            || self.element.attr("data-jawnos-live-focus-within").is_some()
    }

    fn is_checked(&self) -> bool {
        self.element.attr("checked").is_some()
            || (self.element.tag == "option" && self.element.attr("selected").is_some())
    }

    fn is_disabled(&self) -> bool {
        self.element.attr("disabled").is_some()
            || self
                .ancestors
                .iter()
                .any(|ancestor| ancestor.tag == "fieldset" && ancestor.attr("disabled").is_some())
    }

    fn is_first_child(&self) -> bool {
        let Some(parent) = self.ancestors.last() else {
            return false;
        };
        element_children(parent)
            .first()
            .map_or(false, |first| std::ptr::eq(*first, self.element))
    }

    fn is_last_child(&self) -> bool {
        let Some(parent) = self.ancestors.last() else {
            return false;
        };
        element_children(parent)
            .last()
            .map_or(false, |last| std::ptr::eq(*last, self.element))
    }

    fn is_root(&self) -> bool {
        self.ancestors.is_empty()
    }

    fn child_position(&self) -> Option<(usize, usize)> {
        let parent = self.ancestors.last()?;
        let siblings = element_children(parent);
        let index = siblings
            .iter()
            .position(|child| std::ptr::eq(*child, self.element))?;
        Some((index + 1, siblings.len()))
    }

    fn type_position(&self) -> Option<(usize, usize)> {
        let parent = self.ancestors.last()?;
        let siblings: Vec<&Element> = element_children(parent)
            .into_iter()
            .filter(|child| child.tag == self.element.tag)
            .collect();
        let index = siblings
            .iter()
            .position(|child| std::ptr::eq(*child, self.element))?;
        Some((index + 1, siblings.len()))
    }

    fn language(&self) -> Option<String> {
        if let Some(lang) = self.element.attr("lang") {
            return Some(lang.to_string());
        }
        self.ancestors
            .iter()
            .rev()
            .find_map(|ancestor| ancestor.attr("lang"))
            .map(str::to_string)
    }

    fn is_empty(&self) -> bool {
        self.element.children.is_empty()
    }

    fn is_required(&self) -> bool {
        matches!(self.element.tag.as_str(), "input" | "select" | "textarea")
            && self.element.attr("required").is_some()
    }

    fn is_optional(&self) -> bool {
        matches!(self.element.tag.as_str(), "input" | "select" | "textarea")
            && self.element.attr("required").is_none()
    }

    fn is_read_write(&self) -> bool {
        (matches!(self.element.tag.as_str(), "input" | "textarea")
            && self.element.attr("readonly").is_none()
            && !self.is_disabled())
            || self
                .element
                .attr("contenteditable")
                .map_or(false, |value| !value.eq_ignore_ascii_case("false"))
    }

    fn is_enabled(&self) -> bool {
        matches!(
            self.element.tag.as_str(),
            "input" | "button" | "select" | "textarea" | "option" | "optgroup" | "fieldset"
        ) && !self.is_disabled()
    }

    fn range_status(&self) -> Option<bool> {
        if self.element.tag != "input" {
            return None;
        }
        let kind = self
            .element
            .attr("type")
            .unwrap_or("text")
            .to_ascii_lowercase();
        let value = self.element.attr("value").unwrap_or("").to_string();
        let checked = self.element.attr("checked").is_some();
        crate::forms::control_range_status(
            &self.element.tag,
            &kind,
            &value,
            checked,
            |name| self.element.attr(name).map(|value| value.to_string()),
        )
    }

    fn validity(&self) -> Option<bool> {
        if self.element.tag == "form" {
            let mut valid = true;
            let mut chain: Vec<&Element> = self.ancestors.to_vec();
            chain.push(self.element);
            walk_form_children_validity(&self.element.children, &chain, &mut valid);
            return Some(valid);
        }
        tree_control_validity(self.element, self.ancestors)
    }

    fn is_placeholder_shown(&self) -> bool {
        match self.element.tag.as_str() {
            "input" => {
                self.element.attr("placeholder").is_some()
                    && self
                        .element
                        .attr("value")
                        .map_or(true, |value| value.is_empty())
            }
            "textarea" => {
                self.element.attr("placeholder").is_some()
                    && self.element.text_content().is_empty()
            }
            _ => false,
        }
    }

    fn has_descendant_matching(&self, compound: &CompoundSelector, direct_child: bool) -> bool {
        if direct_child {
            let mut child_ancestors: Vec<&Element> = self.ancestors.to_vec();
            child_ancestors.push(self.element);
            return element_children(self.element).iter().any(|child| {
                let target = ElementTreeTarget {
                    element: child,
                    ancestors: &child_ancestors,
                };
                compound.matches(&target)
            });
        }
        tree_has_descendant(self.element, self.ancestors, compound)
    }

    fn has_sibling_matching(&self, compound: &CompoundSelector, following: bool) -> bool {
        let Some(parent) = self.ancestors.last() else {
            return false;
        };
        let siblings = element_children(parent);
        let Some(position) = siblings
            .iter()
            .position(|child| std::ptr::eq(*child, self.element))
        else {
            return false;
        };
        let matches = |child: &Element| {
            let target = ElementTreeTarget {
                element: child,
                ancestors: self.ancestors,
            };
            compound.matches(&target)
        };
        if following {
            siblings[position + 1..].iter().any(|child| matches(child))
        } else {
            siblings.get(position + 1).map_or(false, |child| matches(child))
        }
    }
}

fn tree_has_descendant(
    element: &Element,
    ancestors: &[&Element],
    compound: &CompoundSelector,
) -> bool {
    let mut child_ancestors: Vec<&Element> = ancestors.to_vec();
    child_ancestors.push(element);
    for child in element_children(element) {
        let target = ElementTreeTarget {
            element: child,
            ancestors: &child_ancestors,
        };
        if compound.matches(&target) {
            return true;
        }
        if tree_has_descendant(child, &child_ancestors, compound) {
            return true;
        }
    }
    false
}

fn tree_control_validity(element: &Element, ancestors: &[&Element]) -> Option<bool> {
    let tag = element.tag.as_str();
    if !matches!(tag, "input" | "textarea" | "select") {
        return None;
    }
    let kind = if tag == "input" {
        element
            .attr("type")
            .unwrap_or("text")
            .to_ascii_lowercase()
    } else {
        String::new()
    };
    if tag == "input"
        && matches!(
            kind.as_str(),
            "hidden" | "button" | "submit" | "reset" | "image"
        )
    {
        return None;
    }
    if element.attr("disabled").is_some()
        || element.attr("readonly").is_some()
        || ancestors.iter().any(|ancestor| {
            ancestor.tag == "fieldset" && ancestor.attr("disabled").is_some()
        })
    {
        return None;
    }
    let (value, checked) = if tag == "input" {
        let checked = element.attr("checked").is_some();
        let value = if kind == "checkbox" || kind == "radio" {
            element.attr("value").unwrap_or("on").to_string()
        } else {
            element.attr("value").unwrap_or("").to_string()
        };
        (value, checked)
    } else if tag == "textarea" {
        (element.text_content(), false)
    } else {
        let options = select_options_in_tree(element);
        let multiple = element.attr("multiple").is_some();
        let mut value = String::new();
        for option in &options {
            if option.attr("selected").is_some() {
                value = option_value_in_tree(option);
                break;
            }
        }
        if !multiple && value.is_empty() && !options.is_empty() {
            value = option_value_in_tree(options[0]);
        }
        (value, false)
    };
    Some(crate::forms::control_value_valid(
        tag,
        &kind,
        &value,
        checked,
        |name| element.attr(name).map(|value| value.to_string()),
    ))
}

fn walk_form_children_validity(
    children: &[HtmlNode],
    ancestors: &[&Element],
    valid: &mut bool,
) {
    for child in children {
        if let HtmlNode::Element(element) = child {
            if let Some(control_valid) = tree_control_validity(element, ancestors) {
                if !control_valid {
                    *valid = false;
                }
            }
            let mut next: Vec<&Element> = ancestors.to_vec();
            next.push(element);
            walk_form_children_validity(&element.children, &next, valid);
        }
    }
}

fn select_options_in_tree(element: &Element) -> Vec<&Element> {
    fn collect<'a>(nodes: &'a [HtmlNode], out: &mut Vec<&'a Element>) {
        for node in nodes {
            if let HtmlNode::Element(element) = node {
                if element.tag == "option" {
                    out.push(element);
                } else {
                    collect(&element.children, out);
                }
            }
        }
    }
    let mut out = Vec::new();
    collect(&element.children, &mut out);
    out
}

fn option_value_in_tree(option: &Element) -> String {
    option
        .attr("value")
        .map(|value| value.to_string())
        .unwrap_or_else(|| option.text_content())
}

fn element_children(parent: &Element) -> Vec<&Element> {
    parent
        .children
        .iter()
        .filter_map(|child| match child {
            HtmlNode::Element(element) => Some(element),
            _ => None,
        })
        .collect()
}

fn previous_element_sibling<'a>(
    element: &'a Element,
    ancestors: &[&'a Element],
) -> Option<&'a Element> {
    let parent = *ancestors.last()?;
    let siblings = element_children(parent);
    let index = siblings
        .iter()
        .position(|candidate| std::ptr::eq(*candidate, element))?;
    if index == 0 {
        None
    } else {
        Some(siblings[index - 1])
    }
}

enum SelectorPiece {
    Compound(String),
    Combinator(Combinator),
}

fn split_selector(text: &str) -> Option<Vec<SelectorPiece>> {
    let mut pieces = Vec::new();
    let mut current = String::new();
    let mut quote: Option<char> = None;
    let mut brackets = 0usize;
    let mut parens = 0usize;
    for ch in text.chars() {
        if let Some(open) = quote {
            current.push(ch);
            if ch == open || ch == '\n' || ch == '\r' {
                quote = None;
            }
            continue;
        }
        match ch {
            '"' | '\'' if brackets > 0 || parens > 0 => {
                quote = Some(ch);
                current.push(ch);
            }
            '[' => {
                brackets += 1;
                current.push(ch);
            }
            ']' => {
                if brackets == 0 {
                    return None;
                }
                brackets -= 1;
                current.push(ch);
            }
            '(' => {
                parens += 1;
                current.push(ch);
            }
            ')' => {
                if parens == 0 {
                    return None;
                }
                parens -= 1;
                current.push(ch);
            }
            _ if brackets > 0 || parens > 0 => current.push(ch),
            c if c.is_whitespace() => {
                if !current.is_empty() {
                    pieces.push(SelectorPiece::Compound(std::mem::take(&mut current)));
                }
            }
            '>' | '+' | '~' => {
                if !current.is_empty() {
                    pieces.push(SelectorPiece::Compound(std::mem::take(&mut current)));
                }
                if matches!(pieces.last(), None | Some(SelectorPiece::Combinator(_))) {
                    return None;
                }
                let combinator = match ch {
                    '>' => Combinator::Child,
                    '+' => Combinator::AdjacentSibling,
                    '~' => Combinator::GeneralSibling,
                    _ => return None,
                };
                pieces.push(SelectorPiece::Combinator(combinator));
            }
            c => current.push(c),
        }
    }
    if brackets != 0 || parens != 0 || quote.is_some() {
        return None;
    }
    if !current.is_empty() {
        pieces.push(SelectorPiece::Compound(current));
    }
    Some(pieces)
}

/// One media query (a media type, width/height bounds and preference
/// features), e.g. `screen and (min-width: 600px)`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MediaQuery {
    pub not: bool,
    pub media_type: Option<String>,
    pub min_width: Option<i32>,
    pub max_width: Option<i32>,
    pub min_height: Option<i32>,
    pub max_height: Option<i32>,
    /// `prefers-reduced-motion`: `Some(true)` is `reduce`, `Some(false)` is
    /// `no-preference`.
    pub prefers_reduced_motion: Option<bool>,
    /// `hover: hover` (`true`) or `hover: none` (`false`).
    pub hover: Option<bool>,
    /// `pointer: fine` (`true`) or `coarse`/`none` (`false`).
    pub pointer_fine: Option<bool>,
    /// `any-pointer: fine` (`true`) or `coarse`/`none` (`false`).
    pub any_pointer_fine: Option<bool>,
}

impl MediaQuery {
    pub fn parse(text: &str) -> Option<MediaQuery> {
        let lower = text.trim().to_ascii_lowercase();
        if lower.is_empty() {
            return None;
        }
        let mut query = MediaQuery {
            not: false,
            media_type: None,
            min_width: None,
            max_width: None,
            min_height: None,
            max_height: None,
            prefers_reduced_motion: None,
            hover: None,
            pointer_fine: None,
            any_pointer_fine: None,
        };
        let mut rest = lower.as_str();
        if let Some(after) = rest.strip_prefix("not ") {
            query.not = true;
            rest = after.trim_start();
        } else if let Some(after) = rest.strip_prefix("only ") {
            rest = after.trim_start();
        }
        let mut expect_condition = true;
        loop {
            rest = rest.trim_start();
            if rest.is_empty() {
                break;
            }
            if let Some(after) = rest.strip_prefix("and ") {
                rest = after.trim_start();
                expect_condition = true;
                continue;
            }
            if rest.starts_with('(') {
                let close = rest.find(')')?;
                let feature = &rest[1..close];
                let (name, value) = feature.split_once(':')?;
                let value = value.trim();
                match name.trim() {
                    "min-width" => {
                        let pixels = parse_media_px(value)?;
                        query.min_width =
                            Some(query.min_width.map_or(pixels, |cur| cur.max(pixels)));
                    }
                    "max-width" => {
                        let pixels = parse_media_px(value)?;
                        query.max_width =
                            Some(query.max_width.map_or(pixels, |cur| cur.min(pixels)));
                    }
                    "width" => {
                        let pixels = parse_media_px(value)?;
                        query.min_width = Some(pixels);
                        query.max_width = Some(pixels);
                    }
                    "min-height" => {
                        let pixels = parse_media_px(value)?;
                        query.min_height =
                            Some(query.min_height.map_or(pixels, |cur| cur.max(pixels)));
                    }
                    "max-height" => {
                        let pixels = parse_media_px(value)?;
                        query.max_height =
                            Some(query.max_height.map_or(pixels, |cur| cur.min(pixels)));
                    }
                    "height" => {
                        let pixels = parse_media_px(value)?;
                        query.min_height = Some(pixels);
                        query.max_height = Some(pixels);
                    }
                    "prefers-reduced-motion" => match value {
                        "reduce" => query.prefers_reduced_motion = Some(true),
                        "no-preference" => query.prefers_reduced_motion = Some(false),
                        _ => return None,
                    },
                    "hover" => match value {
                        "hover" => query.hover = Some(true),
                        "none" => query.hover = Some(false),
                        _ => return None,
                    },
                    "pointer" => match value {
                        "fine" => query.pointer_fine = Some(true),
                        "coarse" | "none" => query.pointer_fine = Some(false),
                        _ => return None,
                    },
                    "any-pointer" => match value {
                        "fine" => query.any_pointer_fine = Some(true),
                        "coarse" | "none" => query.any_pointer_fine = Some(false),
                        _ => return None,
                    },
                    _ => return None,
                }
                rest = &rest[close + 1..];
                expect_condition = false;
                continue;
            }
            let end = rest
                .find(|ch: char| ch.is_whitespace() || ch == '(')
                .unwrap_or(rest.len());
            let word = &rest[..end];
            if !expect_condition && word != "and" {
                return None;
            }
            match word {
                "screen" | "all" | "print" => query.media_type = Some(word.to_string()),
                _ => return None,
            }
            rest = &rest[end..];
            expect_condition = false;
        }
        Some(query)
    }

    /// True when a screen viewport of `width` matches this query (reduced
    /// motion off, desktop hover/fine-pointer defaults).
    pub fn matches(&self, width: i32) -> bool {
        self.matches_viewport(width, i32::MAX, false, true, true, true)
    }

    /// True when this query matches the viewport size and media preferences.
    pub fn matches_viewport(
        &self,
        width: i32,
        height: i32,
        reduced_motion: bool,
        hover: bool,
        pointer_fine: bool,
        any_pointer_fine: bool,
    ) -> bool {
        let type_matches = match self.media_type.as_deref() {
            None | Some("all") | Some("screen") => true,
            _ => false,
        };
        let width_matches = self.min_width.map_or(true, |min| width >= min)
            && self.max_width.map_or(true, |max| width <= max);
        let height_matches = self.min_height.map_or(true, |min| height >= min)
            && self.max_height.map_or(true, |max| height <= max);
        let motion_matches = self
            .prefers_reduced_motion
            .map_or(true, |want| want == reduced_motion);
        let hover_matches = self.hover.map_or(true, |want| want == hover);
        let pointer_matches = self
            .pointer_fine
            .map_or(true, |want| want == pointer_fine);
        let any_pointer_matches = self
            .any_pointer_fine
            .map_or(true, |want| want == any_pointer_fine);
        let matched = type_matches
            && width_matches
            && height_matches
            && motion_matches
            && hover_matches
            && pointer_matches
            && any_pointer_matches;
        if self.not {
            !matched
        } else {
            matched
        }
    }
}

fn parse_media_px(value: &str) -> Option<i32> {
    let value = value.trim();
    let pixels = if let Some(px) = value.strip_suffix("px") {
        px.trim().parse::<i32>().ok()?
    } else if let Some(em) = value.strip_suffix("em") {
        (em.trim().parse::<f64>().ok()? * 16.0).round() as i32
    } else {
        value.parse::<i32>().ok()?
    };
    if pixels < 0 {
        None
    } else {
        Some(pixels)
    }
}

fn parse_media_list(text: &str) -> Option<Vec<MediaQuery>> {
    let mut queries = Vec::new();
    for part in text.split(',') {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        queries.push(MediaQuery::parse(part)?);
    }
    if queries.is_empty() {
        None
    } else {
        Some(queries)
    }
}

/// Evaluate a `window.matchMedia` query list (`a, b` is OR) at the viewport
/// and media preferences. Returns `None` for a query the engine cannot parse.
pub fn match_media_list(
    text: &str,
    width: i32,
    height: i32,
    reduced_motion: bool,
    hover: bool,
    pointer_fine: bool,
    any_pointer_fine: bool,
) -> Option<bool> {
    let queries = parse_media_list(text)?;
    let height = height.max(1);
    Some(queries.iter().any(|query| {
        query.matches_viewport(
            width,
            height,
            reduced_motion,
            hover,
            pointer_fine,
            any_pointer_fine,
        )
    }))
}

/// One CSS rule: selectors and declarations.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Rule {
    pub selectors: Vec<Selector>,
    pub declarations: Vec<Declaration>,
    /// Media queries guarding the rule; `None` applies at every viewport.
    pub media: Option<Vec<MediaQuery>>,
}

/// One stop inside a `@keyframes` rule. `offset` is in basis points
/// (0..=10000), so `from` is 0, `to` is 10000 and 55% is 5500.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Keyframe {
    pub offset: i32,
    pub declarations: Vec<Declaration>,
}

/// A parsed `@keyframes <name> { ... }` rule, kept in source order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Keyframes {
    pub name: String,
    pub frames: Vec<Keyframe>,
}

/// Rightmost-compound rule index: candidate rule indices by id, class, tag and
/// universal, so `compute_style_for` does not scan the whole stylesheet for
/// every element (job 00000494).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RuleIndex {
    pub by_id: BTreeMap<String, Vec<usize>>,
    pub by_class: BTreeMap<String, Vec<usize>>,
    pub by_tag: BTreeMap<String, Vec<usize>>,
    pub universal: Vec<usize>,
}

/// A parsed stylesheet in source order.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct StyleSheet {
    pub rules: Vec<Rule>,
    /// House user-origin rules that override site CSS and inline styles.
    pub user_rules: Vec<Rule>,
    /// `@keyframes` rules by source order (the last rule of a name wins at
    /// animation time).
    pub keyframes: Vec<Keyframes>,
    /// Candidate rules by rightmost compound (kept in step with `rules`).
    pub rule_index: RuleIndex,
    /// Host `prefers-reduced-motion` preference for `for_viewport`.
    pub reduced_motion: bool,
}

/// The house user stylesheet: JawnOS's own readable defaults applied after
/// site CSS (`PagePolicy::house_stylesheet`).
pub const HOUSE_STYLESHEET: &str = "html, body { overflow: auto; } body { color: #111111; font-size: 14px; } p { max-width: 720px; } img[width=\"1\"], img[height=\"1\"], iframe[width=\"1\"], iframe[height=\"1\"], embed[width=\"1\"], embed[height=\"1\"], object[width=\"1\"], object[height=\"1\"] { display: none; }";

impl StyleSheet {
    pub fn parse(css: &str) -> StyleSheet {
        StyleSheet::parse_limited(css, usize::MAX, usize::MAX, usize::MAX)
    }

    /// Parse with the page policy's stylesheet caps: input beyond
    /// `max_bytes` is ignored, at most `max_rules` rules and `max_declarations`
    /// declarations are kept (A4.4 resource policy).
    pub fn parse_limited(
        css: &str,
        max_bytes: usize,
        max_rules: usize,
        max_declarations: usize,
    ) -> StyleSheet {
        let css = strip_comments(css);
        let css = if css.len() > max_bytes {
            let mut end = 0usize;
            for (index, ch) in css.char_indices() {
                if index + ch.len_utf8() > max_bytes {
                    break;
                }
                end = index + ch.len_utf8();
            }
            css[..end].to_string()
        } else {
            css
        };
        let mut remaining_declarations = max_declarations;
        let mut keyframes = Vec::new();
        let rules = parse_rule_list(
            &css,
            None,
            max_rules,
            &mut remaining_declarations,
            &mut keyframes,
        );
        let mut sheet = StyleSheet {
            rules,
            user_rules: Vec::new(),
            keyframes,
            rule_index: RuleIndex::default(),
            reduced_motion: false,
        };
        sheet.rebuild_rule_index();
        sheet
    }

    /// The rules that apply at a viewport of `width` × `height`: plain rules
    /// and matching `@media` rules in source order, with the media guards
    /// cleared.
    pub fn for_viewport(&self, width: i32, height: i32) -> StyleSheet {
        let reduced = self.reduced_motion;
        let height_basis = if height <= 0 { i32::MAX } else { height };
        let filter = |rules: &[Rule]| -> Vec<Rule> {
            rules
                .iter()
                .filter_map(|rule| match &rule.media {
                    None => Some(rule.clone()),
                    Some(queries)
                        if queries.iter().any(|query| {
                            query.matches_viewport(width, height_basis, reduced, true, true, true)
                        }) =>
                    {
                        let mut plain = rule.clone();
                        plain.media = None;
                        Some(plain)
                    }
                    Some(_) => None,
                })
                .collect()
        };
        let mut sheet = StyleSheet {
            rules: filter(&self.rules),
            user_rules: filter(&self.user_rules),
            keyframes: self.keyframes.clone(),
            rule_index: RuleIndex::default(),
            reduced_motion: reduced,
        };
        sheet.rebuild_rule_index();
        sheet
    }

    /// Build the rightmost-compound rule index from the current rules
    /// (source order kept; media-guarded rules are excluded like
    /// `compute_style_for` skips them).
    pub fn rebuild_rule_index(&mut self) {
        let mut index = RuleIndex::default();
        for (order, rule) in self.rules.iter().enumerate() {
            if rule.media.is_some() {
                continue;
            }
            for selector in &rule.selectors {
                let Some(part) = selector.parts.last() else {
                    continue;
                };
                if let Some(id) = &part.id {
                    index.by_id.entry(id.clone()).or_default().push(order);
                } else if !part.classes.is_empty() {
                    for class in &part.classes {
                        index.by_class.entry(class.clone()).or_default().push(order);
                    }
                } else if let Some(tag) = &part.tag {
                    index.by_tag.entry(tag.clone()).or_default().push(order);
                } else {
                    index.universal.push(order);
                }
            }
        }
        for bucket in index
            .by_id
            .values_mut()
            .chain(index.by_class.values_mut())
            .chain(index.by_tag.values_mut())
        {
            bucket.sort_unstable();
            bucket.dedup();
        }
        index.universal.sort_unstable();
        index.universal.dedup();
        self.rule_index = index;
    }

    /// Rule indices whose rightmost compound can match an element with this
    /// id, class attribute and tag, ascending in source order.
    pub fn candidate_rule_indices(
        &self,
        id: Option<&str>,
        class_attr: Option<&str>,
        tag: &str,
    ) -> Vec<usize> {
        let mut out: Vec<usize> = Vec::new();
        if let Some(id) = id {
            if let Some(bucket) = self.rule_index.by_id.get(id) {
                out.extend_from_slice(bucket);
            }
        }
        if let Some(classes) = class_attr {
            for class in classes.split_whitespace() {
                if let Some(bucket) = self.rule_index.by_class.get(class) {
                    out.extend_from_slice(bucket);
                }
            }
        }
        if let Some(bucket) = self.rule_index.by_tag.get(tag) {
            out.extend_from_slice(bucket);
        }
        out.extend_from_slice(&self.rule_index.universal);
        out.sort_unstable();
        out.dedup();
        out
    }

    /// Set the host's `prefers-reduced-motion` preference used by
    /// `for_viewport` (the Manager's `@media (prefers-reduced-motion: reduce)`
    /// rules shorten its window effects to 1ms).
    pub fn set_reduced_motion(&mut self, reduced: bool) {
        self.reduced_motion = reduced;
    }

    /// Parse the house user stylesheet into `user_rules`, which the cascade
    /// applies after site rules and inline styles.
    pub fn apply_house_sheet(&mut self) {
        self.user_rules = StyleSheet::parse(HOUSE_STYLESHEET).rules;
    }

    /// Lowercased names of every attribute named by an attribute selector in
    /// the sheet's rules or house user rules, recursing into `:not()`, `:is()`,
    /// `:where()` and `:has()` (job 00001405). CSS escapes in the selector name
    /// are already decoded by the parser, so `[data\-mode]` reports
    /// `data-mode`.
    pub fn attribute_selector_names(&self) -> std::collections::HashSet<String> {
        let mut names = std::collections::HashSet::new();
        for rule in self.rules.iter().chain(self.user_rules.iter()) {
            for selector in &rule.selectors {
                for part in &selector.parts {
                    collect_attribute_names(part, &mut names);
                }
            }
        }
        names
    }

    /// Drop every user rule (used when the page's styles are reparsed).
    pub fn clear_user_rules(&mut self) {
        self.user_rules.clear();
    }
}

fn supports_condition_true(condition: &str) -> bool {
    let lower = condition.trim().to_ascii_lowercase();
    if let Some(inner) = lower.strip_prefix("not ") {
        return !supports_condition_true(inner);
    }
    const SUPPORTED: &[&str] = &[
        "display",
        "color",
        "background",
        "grid-template-columns",
        "width",
        "height",
        "border",
        "flex",
    ];
    if lower.contains(" and ") {
        return lower.split(" and ").all(supports_condition_true);
    }
    if lower.contains(" or ") {
        return lower.split(" or ").any(supports_condition_true);
    }
    SUPPORTED
        .iter()
        .any(|property| lower.contains(&format!("({property}:")) || lower.contains(&format!("({property} :")))
}

/// Parse a list of rules; `media` is the enclosing `@media` query list, if
/// any (nested `@media` blocks are ignored). `max_rules` and the shared
/// declaration budget stop a huge stylesheet from consuming the page.
fn parse_rule_list(
    css: &str,
    media: Option<&Vec<MediaQuery>>,
    max_rules: usize,
    remaining_declarations: &mut usize,
    keyframes: &mut Vec<Keyframes>,
) -> Vec<Rule> {
    let bytes = css.as_bytes();
    let mut rules = Vec::new();
    let mut index = 0usize;
    while index < bytes.len() {
        if rules.len() >= max_rules || *remaining_declarations == 0 {
            break;
        }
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
                // CSS Syntax 4.3.5: a newline ends an unclosed string as a
                // bad-string token (browsers recover at the line break). A
                // stray quote must drop one rule, not swallow the rest of the
                // page's stylesheet (universal.css .disabled did).
                if byte == q || byte == b'\n' || byte == b'\r' || byte == b'\x0c' {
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
                if byte == q || byte == b'\n' || byte == b'\r' || byte == b'\x0c' {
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
            if let Some(rest) = header.strip_prefix("@media") {
                if media.is_none() {
                    if let Some(queries) = parse_media_list(rest) {
                        let budget = max_rules.saturating_sub(rules.len());
                        let mut inner = parse_rule_list(
                            &body,
                            Some(&queries),
                            budget,
                            remaining_declarations,
                            keyframes,
                        );
                        if inner.len() > budget {
                            inner.truncate(budget);
                        }
                        rules.append(&mut inner);
                    }
                }
            } else if let Some(rest) = header.strip_prefix("@supports") {
                if supports_condition_true(rest) {
                    let budget = max_rules.saturating_sub(rules.len());
                    let mut inner = parse_rule_list(
                        &body,
                        media,
                        budget,
                        remaining_declarations,
                        keyframes,
                    );
                    if inner.len() > budget {
                        inner.truncate(budget);
                    }
                    rules.append(&mut inner);
                }
            } else if let Some(rest) = header
                .strip_prefix("@keyframes")
                .or_else(|| header.strip_prefix("@-webkit-keyframes"))
            {
                let name = rest.trim();
                if !name.is_empty() && media.is_none() {
                    let frames = parse_keyframes_body(&body);
                    if !frames.is_empty() {
                        keyframes.push(Keyframes {
                            name: name.to_string(),
                            frames,
                        });
                    }
                }
            }
            continue;
        }
        let selectors: Vec<Selector> = split_top_level(&header, b',')
            .into_iter()
            .filter_map(|part| Selector::parse(part.trim()))
            .collect();
        if selectors.is_empty() {
            continue;
        }
        let mut declarations = parse_declarations(&body);
        if declarations.is_empty() {
            continue;
        }
        if declarations.len() > *remaining_declarations {
            declarations.truncate(*remaining_declarations);
        }
        *remaining_declarations -= declarations.len();
        rules.push(Rule {
            selectors,
            declarations,
            media: media.cloned(),
        });
    }
    rules
}

/// Parse the blocks inside `@keyframes name { ... }`: each `0%`, `from`,
/// `to` or comma-separated list of stops with its declaration block.
fn parse_keyframes_body(body: &str) -> Vec<Keyframe> {
    let mut frames = Vec::new();
    let bytes = body.as_bytes();
    let mut index = 0usize;
    while index < bytes.len() {
        while index < bytes.len() && bytes[index].is_ascii_whitespace() {
            index += 1;
        }
        if index >= bytes.len() {
            break;
        }
        let header_start = index;
        while index < bytes.len() && bytes[index] != b'{' {
            index += 1;
        }
        if index >= bytes.len() {
            break;
        }
        let header = body[header_start..index].trim().to_string();
        index += 1;
        let body_start = index;
        let mut depth = 1i32;
        while index < bytes.len() && depth > 0 {
            match bytes[index] {
                b'{' => depth += 1,
                b'}' => {
                    depth -= 1;
                    if depth == 0 {
                        break;
                    }
                }
                _ => {}
            }
            index += 1;
        }
        let declarations =
            parse_declarations(body[body_start..index.min(body.len())].trim());
        if index < bytes.len() && bytes[index] == b'}' {
            index += 1;
        }
        for offset in parse_keyframe_offsets(&header) {
            frames.push(Keyframe {
                offset,
                declarations: declarations.clone(),
            });
        }
    }
    frames
}

fn parse_keyframe_offsets(header: &str) -> Vec<i32> {
    let mut out = Vec::new();
    for part in header.split(',') {
        let token = part.trim().to_ascii_lowercase();
        let offset = if token == "from" {
            Some(0)
        } else if token == "to" {
            Some(10000)
        } else if let Some(pct) = token.strip_suffix('%') {
            pct.trim()
                .parse::<f64>()
                .ok()
                .map(|value| (value.clamp(0.0, 100.0) * 100.0).round() as i32)
        } else {
            None
        };
        if let Some(offset) = offset {
            out.push(offset);
        }
    }
    out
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
        let mut important = false;
        if value.to_ascii_lowercase().ends_with("!important") {
            let keep = value.len().saturating_sub("!important".len());
            value = value[..keep].trim().to_string();
            important = true;
        }
        if property.is_empty() || value.is_empty() {
            continue;
        }
        out.push(Declaration {
            property,
            value,
            important,
        });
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
            if byte == q || byte == b'\n' || byte == b'\r' || byte == b'\x0c' {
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
    let mut saw_part = false;
    if index < bytes.len() && bytes[index] == b'*' {
        index += 1;
        saw_part = true;
    } else if index < bytes.len() && (bytes[index].is_ascii_alphabetic() || bytes[index] == b'-')
    {
        let start = index;
        while index < bytes.len() && is_ident_byte(bytes[index]) {
            index += 1;
        }
        selector.tag = Some(word[start..index].to_ascii_lowercase());
        saw_part = true;
    }
    while index < bytes.len() {
        let marker = bytes[index];
        if marker == b'[' {
            let close = word[index + 1..].find(']')? + index + 1;
            let attribute = parse_attribute_selector(&word[index + 1..close])?;
            selector.attributes.push(attribute);
            index = close + 1;
            saw_part = true;
            continue;
        }
        if marker == b':' {
            index += 1;
            let start = index;
            while index < bytes.len() && is_ident_byte(bytes[index]) {
                index += 1;
            }
            let name = word[start..index].to_ascii_lowercase();
            if name.is_empty() {
                return None;
            }
            if name == "not" {
                if index >= bytes.len() || bytes[index] != b'(' {
                    return None;
                }
                let close = find_matching_paren(word, index)?;
                let inner = parse_compound(word[index + 1..close].trim())?;
                selector.pseudos.push(PseudoClass::Not(Box::new(inner)));
                index = close + 1;
            } else if name == "is" || name == "where" {
                if index >= bytes.len() || bytes[index] != b'(' {
                    return None;
                }
                let close = find_matching_paren(word, index)?;
                let list = parse_compound_list(word[index + 1..close].trim())?;
                selector.pseudos.push(if name == "is" {
                    PseudoClass::Is(list)
                } else {
                    PseudoClass::Where(list)
                });
                index = close + 1;
            } else if name == "has" {
                if index >= bytes.len() || bytes[index] != b'(' {
                    return None;
                }
                let close = find_matching_paren(word, index)?;
                let argument = word[index + 1..close].trim();
                let (combinator, rest) = if let Some(rest) = argument.strip_prefix('>') {
                    (HasCombinator::Child, rest.trim())
                } else if let Some(rest) = argument.strip_prefix('+') {
                    (HasCombinator::NextSibling, rest.trim())
                } else if let Some(rest) = argument.strip_prefix('~') {
                    (HasCombinator::SubsequentSibling, rest.trim())
                } else {
                    (HasCombinator::Descendant, argument)
                };
                let selectors = parse_compound_list(rest)?;
                selector.pseudos.push(PseudoClass::Has { combinator, selectors });
                index = close + 1;
            } else if name == "lang" {
                if index >= bytes.len() || bytes[index] != b'(' {
                    return None;
                }
                let close = find_matching_paren(word, index)?;
                let languages: Vec<String> = word[index + 1..close]
                    .split(',')
                    .map(|part| part.trim().to_ascii_lowercase())
                    .filter(|part| !part.is_empty())
                    .collect();
                if languages.is_empty() {
                    return None;
                }
                selector.pseudos.push(PseudoClass::Lang(languages));
                index = close + 1;
            } else if matches!(
                name.as_str(),
                "nth-child" | "nth-last-child" | "nth-of-type" | "nth-last-of-type"
            ) {
                if index >= bytes.len() || bytes[index] != b'(' {
                    return None;
                }
                let close = find_matching_paren(word, index)?;
                let nth = AnPlusB::parse(word[index + 1..close].trim())?;
                selector.pseudos.push(match name.as_str() {
                    "nth-child" => PseudoClass::NthChild(nth),
                    "nth-last-child" => PseudoClass::NthLastChild(nth),
                    "nth-of-type" => PseudoClass::NthOfType(nth),
                    _ => PseudoClass::NthLastOfType(nth),
                });
                index = close + 1;
            } else {
                let pseudo = match name.as_str() {
                    "checked" => PseudoClass::Checked,
                    "disabled" => PseudoClass::Disabled,
                    "first-child" => PseudoClass::FirstChild,
                    "last-child" => PseudoClass::LastChild,
                    "root" => PseudoClass::Root,
                    "only-child" => PseudoClass::OnlyChild,
                    "first-of-type" => PseudoClass::FirstOfType,
                    "last-of-type" => PseudoClass::LastOfType,
                    "only-of-type" => PseudoClass::OnlyOfType,
                    "empty" => PseudoClass::Empty,
                    "focus" => PseudoClass::Focus,
                    "focus-within" => PseudoClass::FocusWithin,
                    "focus-visible" => PseudoClass::FocusVisible,
                    "placeholder-shown" => PseudoClass::PlaceholderShown,
                    "valid" => PseudoClass::Valid,
                    "invalid" => PseudoClass::Invalid,
                    "required" => PseudoClass::Required,
                    "optional" => PseudoClass::Optional,
                    "read-only" => PseudoClass::ReadOnly,
                    "read-write" => PseudoClass::ReadWrite,
                    "enabled" => PseudoClass::Enabled,
                    "in-range" => PseudoClass::InRange,
                    "out-of-range" => PseudoClass::OutOfRange,
                    _ => return None,
                };
                selector.pseudos.push(pseudo);
            }
            saw_part = true;
            continue;
        }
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

fn find_matching_paren(word: &str, open: usize) -> Option<usize> {
    let bytes = word.as_bytes();
    let mut depth = 0i32;
    let mut quote: Option<u8> = None;
    let mut index = open;
    while index < bytes.len() {
        let byte = bytes[index];
        if let Some(q) = quote {
            if byte == q || byte == b'\n' || byte == b'\r' || byte == b'\x0c' {
                quote = None;
            }
        } else if byte == b'"' || byte == b'\'' {
            quote = Some(byte);
        } else if byte == b'(' {
            depth += 1;
        } else if byte == b')' {
            depth -= 1;
            if depth == 0 {
                return Some(index);
            }
        }
        index += 1;
    }
    None
}

fn parse_compound_list(text: &str) -> Option<Vec<CompoundSelector>> {
    let bytes = text.as_bytes();
    let mut list = Vec::new();
    let mut depth = 0i32;
    let mut quote: Option<u8> = None;
    let mut start = 0usize;
    for index in 0..bytes.len() {
        let byte = bytes[index];
        if let Some(q) = quote {
            if byte == q || byte == b'\n' || byte == b'\r' || byte == b'\x0c' {
                quote = None;
            }
            continue;
        }
        match byte {
            b'"' | b'\'' => quote = Some(byte),
            b'(' | b'[' => depth += 1,
            b')' | b']' => depth -= 1,
            b',' if depth == 0 => {
                let part = text[start..index].trim();
                if part.is_empty() {
                    return None;
                }
                list.push(parse_compound(part)?);
                start = index + 1;
            }
            _ => {}
        }
    }
    let part = text[start..].trim();
    if part.is_empty() {
        return None;
    }
    list.push(parse_compound(part)?);
    Some(list)
}

/// Collect the lowercased attribute names in one compound selector and inside
/// its `:not()`, `:is()`, `:where()` and `:has()` pseudo-classes (job 00001405).
fn collect_attribute_names(
    part: &CompoundSelector,
    names: &mut std::collections::HashSet<String>,
) {
    for attribute in &part.attributes {
        names.insert(attribute.name.to_ascii_lowercase());
    }
    for pseudo in &part.pseudos {
        match pseudo {
            PseudoClass::Not(inner) => collect_attribute_names(inner, names),
            PseudoClass::Is(list) | PseudoClass::Where(list) => {
                for inner in list {
                    collect_attribute_names(inner, names);
                }
            }
            PseudoClass::Has { selectors, .. } => {
                for inner in selectors {
                    collect_attribute_names(inner, names);
                }
            }
            _ => {}
        }
    }
}

fn parse_attribute_selector(inner: &str) -> Option<AttributeSelector> {
    let inner = inner.trim();
    if inner.is_empty() {
        return None;
    }
    let bytes = inner.as_bytes();
    let mut index = 0usize;
    while index < bytes.len() {
        let byte = bytes[index];
        if byte == b'\\' {
            // A backslash escape is part of the attribute name (`data\-mode`,
            // `data-\6d ode`); skip the escape so the name scan reaches the
            // real end (job 00001405).
            index += 1;
            if index >= bytes.len() {
                break;
            }
            if bytes[index].is_ascii_hexdigit() {
                let start = index;
                while index < bytes.len() && index - start < 6 && bytes[index].is_ascii_hexdigit() {
                    index += 1;
                }
                if index < bytes.len() && bytes[index].is_ascii_whitespace() {
                    index += 1;
                }
            } else {
                let ch = inner[index..].chars().next()?;
                index += ch.len_utf8();
            }
            continue;
        }
        if byte >= 0x80 {
            let ch = inner[index..].chars().next()?;
            index += ch.len_utf8();
            continue;
        }
        if byte.is_ascii_whitespace()
            || matches!(byte, b'=' | b'~' | b'^' | b'$' | b'*' | b'|')
        {
            break;
        }
        index += 1;
    }
    let name = decode_css_escapes(inner[..index].trim()).to_ascii_lowercase();
    if name.is_empty() {
        return None;
    }
    let rest = inner[index..].trim();
    if rest.is_empty() {
        return Some(AttributeSelector {
            name,
            operator: AttributeOperator::Exists,
            value: None,
            case_insensitive: false,
        });
    }
    let (operator, raw_value) = if let Some(value) = rest.strip_prefix("~=") {
        (AttributeOperator::Includes, value)
    } else if let Some(value) = rest.strip_prefix("^=") {
        (AttributeOperator::Prefix, value)
    } else if let Some(value) = rest.strip_prefix("$=") {
        (AttributeOperator::Suffix, value)
    } else if let Some(value) = rest.strip_prefix("*=") {
        (AttributeOperator::Substring, value)
    } else if let Some(value) = rest.strip_prefix('=') {
        (AttributeOperator::Equals, value)
    } else {
        return None;
    };
    let raw_value = raw_value.trim();
    let (value, flag) = if raw_value.starts_with('"') || raw_value.starts_with('\'') {
        let quote = raw_value.as_bytes()[0] as char;
        let rest = &raw_value[1..];
        let close = rest.find(quote)?;
        (&rest[..close], rest[close + 1..].trim())
    } else {
        let mut parts = raw_value.splitn(2, char::is_whitespace);
        let value = parts.next().unwrap_or("");
        let flag = parts.next().unwrap_or("").trim();
        (value, flag)
    };
    let case_insensitive = match flag.to_ascii_lowercase().as_str() {
        "" | "s" => false,
        "i" => true,
        _ => return None,
    };
    Some(AttributeSelector {
        name,
        operator,
        value: Some(jawn_web_text::html::decode_entities(value)),
        case_insensitive,
    })
}

fn is_ident_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_'
}

/// Decode CSS backslash escapes in a selector name (`data\-mode` and
/// `data-\6d ode` both become `data-mode`; job 00001405). A backslash followed
/// by one to six hex digits is a code point, with one optional following
/// whitespace consumed; any other backslash escapes the next character.
fn decode_css_escapes(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut out = String::with_capacity(text.len());
    let mut index = 0usize;
    while index < bytes.len() {
        if bytes[index] != b'\\' {
            let Some(ch) = text[index..].chars().next() else {
                break;
            };
            out.push(ch);
            index += ch.len_utf8();
            continue;
        }
        index += 1;
        if index >= bytes.len() {
            break;
        }
        if bytes[index].is_ascii_hexdigit() {
            let start = index;
            while index < bytes.len() && index - start < 6 && bytes[index].is_ascii_hexdigit() {
                index += 1;
            }
            let value = u32::from_str_radix(&text[start..index], 16).unwrap_or(0xFFFD);
            if index < bytes.len() && bytes[index].is_ascii_whitespace() {
                index += 1;
            }
            out.push(char::from_u32(value).unwrap_or('\u{FFFD}'));
        } else {
            let Some(ch) = text[index..].chars().next() else {
                break;
            };
            out.push(ch);
            index += ch.len_utf8();
        }
    }
    out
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
    fn parses_and_matches_combinators_and_attribute_selectors() {
        let child = Selector::parse("section > div > p").unwrap();
        assert_eq!(child.combinators, vec![Combinator::Child, Combinator::Child]);
        let section = el("section", &[]);
        let div = el("div", &[]);
        let p = el("p", &[]);
        assert!(child.matches(&p, &[&section, &div]));
        assert!(!child.matches(&p, &[&div]));

        let mixed = Selector::parse("body > div p + span ~ i").unwrap();
        assert_eq!(
            mixed.combinators,
            vec![
                Combinator::Child,
                Combinator::Descendant,
                Combinator::AdjacentSibling,
                Combinator::GeneralSibling,
            ]
        );
        // Sibling combinators need the live DOM, not a bare ancestor chain.
        assert!(!mixed.matches(&el("i", &[]), &[]));
        assert!(Selector::parse("div >").is_none());
        assert!(Selector::parse("> div").is_none());
        assert!(Selector::parse("div > > p").is_none());

        let by_attr = Selector::parse("input[type=\"checkbox\"]").unwrap();
        let boxed = el("input", &[("type", "checkbox")]);
        assert!(by_attr.matches(&boxed, &[]));
        let text = el("input", &[("type", "text")]);
        assert!(!by_attr.matches(&text, &[]));
        let exists = Selector::parse("[disabled]").unwrap();
        assert!(exists.matches(&el("input", &[("disabled", "")]), &[]));
        assert!(!exists.matches(&el("input", &[]), &[]));
        let classes = Selector::parse("[class~=box]").unwrap();
        assert!(classes.matches(&el("div", &[("class", "a box")]), &[]));
        let prefix = Selector::parse("[name^=user]").unwrap();
        assert!(prefix.matches(&el("input", &[("name", "username")]), &[]));
        let suffix = Selector::parse("[name$=name]").unwrap();
        assert!(suffix.matches(&el("input", &[("name", "username")]), &[]));
        let contains = Selector::parse("[title*=ell]").unwrap();
        assert!(contains.matches(&el("div", &[("title", "hello")]), &[]));
        assert!(contains.specificity() > Selector::parse("div").unwrap().specificity());
    }

    #[test]
    fn parses_and_matches_pseudo_classes() {
        let checked = Selector::parse("input:checked").unwrap();
        assert!(checked.matches(&el("input", &[("checked", "")]), &[]));
        assert!(!checked.matches(&el("input", &[]), &[]));
        let disabled = Selector::parse("input:disabled").unwrap();
        assert!(disabled.matches(&el("input", &[("disabled", "")]), &[]));
        assert!(!disabled.matches(&el("input", &[]), &[]));

        let empty = Selector::parse("div:empty").unwrap();
        assert!(empty.matches(&el("div", &[]), &[]));
        let mut filled = el("div", &[]);
        filled.children.push(jawn_web_text::html::Node::Text("x".into()));
        assert!(!empty.matches(&filled, &[]));

        let not_hidden = Selector::parse("div:not(.hidden)").unwrap();
        assert!(not_hidden.matches(&el("div", &[("class", "box")]), &[]));
        assert!(!not_hidden.matches(&el("div", &[("class", "hidden box")]), &[]));
        let not_disabled = Selector::parse("input:not(:disabled)").unwrap();
        assert!(not_disabled.matches(&el("input", &[]), &[]));
        assert!(!not_disabled.matches(&el("input", &[("disabled", "")]), &[]));
        assert!(
            Selector::parse("div:not(.x)").unwrap().specificity()
                > Selector::parse("div").unwrap().specificity()
        );
        // Sibling pseudo-classes need the live DOM's sibling list.
        assert!(!Selector::parse("li:first-child")
            .unwrap()
            .matches(&el("li", &[]), &[]));
        assert!(Selector::parse(":bogus").is_none());
        assert!(Selector::parse(":not()").is_none());
        assert!(Selector::parse(":not(div > p)").is_none());
    }

    #[test]
    fn matches_tree_resolves_sibling_combinators_and_pseudo_classes() {
        let mut div = el("div", &[]);
        div.children.push(HtmlNode::Element(el("p", &[("class", "one")])));
        div.children.push(HtmlNode::Element(el("p", &[])));
        div.children.push(HtmlNode::Element(el("span", &[])));
        let p1 = match &div.children[0] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        let p2 = match &div.children[1] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        let span = match &div.children[2] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        let ancestors = [&div];
        assert!(Selector::parse("p:first-child")
            .unwrap()
            .matches_tree(p1, &ancestors));
        assert!(!Selector::parse("p:first-child")
            .unwrap()
            .matches_tree(p2, &ancestors));
        assert!(Selector::parse("p + p")
            .unwrap()
            .matches_tree(p2, &ancestors));
        assert!(!Selector::parse("p + p")
            .unwrap()
            .matches_tree(p1, &ancestors));
        assert!(Selector::parse("p ~ span")
            .unwrap()
            .matches_tree(span, &ancestors));
        assert!(Selector::parse("span:last-child")
            .unwrap()
            .matches_tree(span, &ancestors));
        assert!(Selector::parse("div > p:not(.one)")
            .unwrap()
            .matches_tree(p2, &ancestors));
        assert!(!Selector::parse("div > p:not(.one)")
            .unwrap()
            .matches_tree(p1, &ancestors));
        let mut fieldset = el("fieldset", &[("disabled", "")]);
        fieldset
            .children
            .push(HtmlNode::Element(el("input", &[])));
        let input = match &fieldset.children[0] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        assert!(Selector::parse("input:disabled")
            .unwrap()
            .matches_tree(input, &[&fieldset]));
    }

    #[test]
    fn matches_tree_checks_validity_pseudo_classes() {
        let invalid = Selector::parse("input:invalid").unwrap();
        let required = el("input", &[("required", "")]);
        assert!(invalid.matches_tree(&required, &[]));
        let filled = el("input", &[("required", ""), ("value", "x")]);
        assert!(!invalid.matches_tree(&filled, &[]));
        assert!(Selector::parse("input:valid")
            .unwrap()
            .matches_tree(&filled, &[]));
        let mut form = el("form", &[]);
        form.children
            .push(HtmlNode::Element(el("input", &[("required", "")])));
        assert!(Selector::parse("form:invalid")
            .unwrap()
            .matches_tree(&form, &[]));
        assert!(!Selector::parse("form:valid")
            .unwrap()
            .matches_tree(&form, &[]));
    }

    #[test]
    fn selector_lists_keep_functional_pseudo_arguments_whole() {
        // A comma inside :where()/:is() belongs to its selector list, not the
        // top-level rule header; splitting on it leaked `img[class*="thumb"]`
        // as a two-class top-level selector that beat the thumb class's own
        // 3px radius with the zero-specificity rule's 12px.
        let sheet = StyleSheet::parse(
            ":where(button, img[class*=\"thumb\"], .jonathan) { border-radius: 12px }",
        );
        assert_eq!(sheet.rules.len(), 1);
        assert_eq!(sheet.rules[0].selectors.len(), 1, "one selector, not its comma parts");
        assert_eq!(sheet.rules[0].selectors[0].specificity(), 0, ":where keeps zero specificity");
        assert!(sheet.rules[0].selectors[0]
            .matches(&el("img", &[("class", "tiny_thumb")]), &[]));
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
        assert_eq!(declarations[0].value, "#fff");
        assert!(!declarations[0].important);
        assert_eq!(declarations[1].value, "red");
        assert!(declarations[1].important);
        assert_eq!(
            parse_declarations("color: blue !IMPORTANT")[0],
            Declaration {
                property: "color".into(),
                value: "blue".into(),
                important: true,
            }
        );
    }

    #[test]
    fn parses_media_queries_and_filters_by_viewport() {
        let sheet = StyleSheet::parse(
            "div { color: red } @media (min-width: 600px) { div { color: blue } } \
             @media screen and (max-width: 500px) { .x { color: green } } \
             @media print { div { color: black } } @keyframes spin { from { color: red } }",
        );
        assert_eq!(sheet.rules.len(), 4);
        assert!(sheet.rules[0].media.is_none());
        assert!(sheet.rules[1].media.is_some());
        assert!(sheet.rules[2].media.is_some());
        let wide = sheet.for_viewport(700, 400);
        assert_eq!(wide.rules.len(), 2);
        assert!(wide.rules.iter().all(|rule| rule.media.is_none()));
        let narrow = sheet.for_viewport(400, 800);
        assert_eq!(narrow.rules.len(), 2);

        let min = MediaQuery::parse("(min-width: 600px)").unwrap();
        assert!(min.matches(600));
        assert!(!min.matches(599));
        assert!(MediaQuery::parse("not print").unwrap().matches(400));
        assert!(!MediaQuery::parse("print").unwrap().matches(400));
        assert_eq!(parse_media_list("screen, print").unwrap().len(), 2);
        let tall = MediaQuery::parse("(min-height: 100px)").unwrap();
        assert!(tall.matches_viewport(400, 120, false, true, true, true));
        assert!(!tall.matches_viewport(400, 80, false, true, true, true));
        let reduced = MediaQuery::parse("(prefers-reduced-motion: reduce)").unwrap();
        assert!(reduced.matches_viewport(400, 300, true, true, true, true));
        assert!(!reduced.matches_viewport(400, 300, false, true, true, true));
        assert_eq!(
            match_media_list("(prefers-reduced-motion: reduce)", 400, 300, true, true, true, true),
            Some(true)
        );
        let motion_sheet = StyleSheet::parse(
            "@media (prefers-reduced-motion: reduce) { p { animation-duration: 1ms; } }",
        );
        assert_eq!(motion_sheet.for_viewport(400, 300).rules.len(), 0);
        let mut with_motion = motion_sheet;
        with_motion.set_reduced_motion(true);
        assert_eq!(with_motion.for_viewport(400, 300).rules.len(), 1);
        assert!(MediaQuery::parse("bogus").is_none());
    }

    #[test]
    fn parses_an_plus_b_formulas() {
        let odd = AnPlusB::parse("odd").unwrap();
        assert_eq!((odd.a, odd.b), (2, 1));
        assert!(odd.matches(1) && odd.matches(3) && !odd.matches(2));
        assert_eq!(AnPlusB::parse("2n + 1"), Some(AnPlusB { a: 2, b: 1 }));
        assert_eq!(AnPlusB::parse("even"), Some(AnPlusB { a: 2, b: 0 }));
        assert_eq!(AnPlusB::parse("n"), Some(AnPlusB { a: 1, b: 0 }));
        assert_eq!(AnPlusB::parse("-n+3"), Some(AnPlusB { a: -1, b: 3 }));
        assert_eq!(AnPlusB::parse("3"), Some(AnPlusB { a: 0, b: 3 }));
        assert!(AnPlusB::parse("bogus").is_none());
        assert!(AnPlusB::parse("").is_none());
        assert!(AnPlusB::parse("2n+").is_none());
        let first_three = AnPlusB { a: -1, b: 3 };
        assert!(first_three.matches(1) && first_three.matches(3));
        assert!(!first_three.matches(4));
    }

    #[test]
    fn parses_selector_lists_and_nth_pseudo_classes() {
        let is = Selector::parse("div:is(.a, .b)").unwrap();
        assert_eq!(is.parts[0].pseudos.len(), 1);
        assert!(matches!(is.parts[0].pseudos[0], PseudoClass::Is(_)));
        assert!(is.matches(&el("div", &[("class", "a")]), &[]));
        assert!(is.matches(&el("div", &[("class", "b")]), &[]));
        assert!(!is.matches(&el("div", &[("class", "c")]), &[]));
        let where_sel = Selector::parse("div:where(.a, [data-x])").unwrap();
        assert!(where_sel.matches(&el("div", &[("data-x", "")]), &[]));
        assert!(matches!(
            where_sel.parts[0].pseudos[0],
            PseudoClass::Where(_)
        ));

        let class_spec = Selector::parse(".a").unwrap().specificity();
        assert_eq!(
            Selector::parse(":is(.a, .b)").unwrap().specificity(),
            class_spec
        );
        assert_eq!(Selector::parse(":where(.a, .b)").unwrap().specificity(), 0);
        assert_eq!(
            Selector::parse(":is(div, .a)").unwrap().specificity(),
            class_spec,
            ":is takes its most specific argument"
        );

        let nth = Selector::parse("li:nth-child(2n+1)").unwrap();
        assert_eq!(
            nth.parts[0].pseudos[0],
            PseudoClass::NthChild(AnPlusB { a: 2, b: 1 })
        );
        for bad in [":is()", ":where()", ":is(.a,)", ":nth-child()", ":nth-child(2x)"] {
            assert!(Selector::parse(bad).is_none(), "{bad}");
        }
    }

    #[test]
    fn matches_tree_resolves_nth_child_and_of_type() {
        let mut div = el("div", &[]);
        div.children.push(HtmlNode::Element(el("p", &[])));
        div.children.push(HtmlNode::Element(el("span", &[])));
        div.children.push(HtmlNode::Element(el("p", &[])));
        div.children.push(HtmlNode::Element(el("p", &[])));
        let children: Vec<&Element> = div
            .children
            .iter()
            .filter_map(|child| match child {
                HtmlNode::Element(element) => Some(element),
                _ => None,
            })
            .collect();
        let first_p = children[0];
        let span = children[1];
        let second_p = children[2];
        let third_p = children[3];

        let root_sel = Selector::parse("div:root").unwrap();
        assert!(root_sel.matches_tree(&div, &[]));
        assert!(!root_sel.matches_tree(first_p, &[&div]));

        let nth = Selector::parse("p:nth-of-type(2)").unwrap();
        assert!(nth.matches_tree(second_p, &[&div]));
        assert!(!nth.matches_tree(first_p, &[&div]));
        assert!(!nth.matches_tree(third_p, &[&div]));

        let nth_child = Selector::parse("p:nth-child(3)").unwrap();
        assert!(nth_child.matches_tree(second_p, &[&div]));
        assert!(!nth_child.matches_tree(first_p, &[&div]));

        let only = Selector::parse("span:only-of-type").unwrap();
        assert!(only.matches_tree(span, &[&div]));
        assert!(!Selector::parse("p:only-of-type")
            .unwrap()
            .matches_tree(third_p, &[&div]));
        let last = Selector::parse("p:last-of-type").unwrap();
        assert!(last.matches_tree(third_p, &[&div]));
        assert!(!last.matches_tree(second_p, &[&div]));
        let last_child = Selector::parse("p:last-child").unwrap();
        assert!(last_child.matches_tree(third_p, &[&div]));
        assert!(!last_child.matches_tree(second_p, &[&div]));
    }

    #[test]
    fn parses_and_matches_form_state_pseudo_classes() {
        for (source, expected) in [
            ("input:required", PseudoClass::Required),
            ("input:optional", PseudoClass::Optional),
            ("input:read-only", PseudoClass::ReadOnly),
            ("input:read-write", PseudoClass::ReadWrite),
            ("button:enabled", PseudoClass::Enabled),
            ("input:in-range", PseudoClass::InRange),
            ("input:out-of-range", PseudoClass::OutOfRange),
        ] {
            let selector = Selector::parse(source).unwrap();
            assert_eq!(selector.parts[0].pseudos[0], expected, "{source}");
        }
        let required = Selector::parse("input:required").unwrap();
        let required_el = el("input", &[("required", "")]);
        assert!(required.matches(&required_el, &[]));
        assert!(required.matches_tree(&required_el, &[]));
        assert!(!required.matches(&el("input", &[]), &[]));
        let optional = Selector::parse("input:optional").unwrap();
        assert!(optional.matches(&el("input", &[]), &[]));
        assert!(!optional.matches(&required_el, &[]));
        assert!(!Selector::parse("div:optional")
            .unwrap()
            .matches(&el("div", &[]), &[]));

        let read_write = Selector::parse("input:read-write").unwrap();
        let read_only = Selector::parse("input:read-only").unwrap();
        assert!(read_write.matches(&el("input", &[]), &[]));
        assert!(read_only.matches(&el("input", &[("readonly", "")]), &[]));
        assert!(!read_write.matches(&el("input", &[("readonly", "")]), &[]));
        let editable = el("div", &[("contenteditable", "true")]);
        let read_write_any = Selector::parse(":read-write").unwrap();
        assert!(read_write_any.matches(&editable, &[]));
        assert!(Selector::parse("div:read-only")
            .unwrap()
            .matches(&el("div", &[]), &[]));

        let enabled = Selector::parse("button:enabled").unwrap();
        let disabled = Selector::parse("button:disabled").unwrap();
        assert!(enabled.matches(&el("button", &[]), &[]));
        assert!(disabled.matches(&el("button", &[("disabled", "")]), &[]));
        assert!(!enabled.matches(&el("button", &[("disabled", "")]), &[]));

        let in_range = Selector::parse("input:in-range").unwrap();
        let out_of_range = Selector::parse("input:out-of-range").unwrap();
        let ranged = el(
            "input",
            &[("type", "number"), ("min", "0"), ("max", "10"), ("value", "5")],
        );
        assert!(in_range.matches(&ranged, &[]));
        assert!(!out_of_range.matches(&ranged, &[]));
        let high = el(
            "input",
            &[("type", "number"), ("min", "0"), ("max", "10"), ("value", "20")],
        );
        assert!(out_of_range.matches(&high, &[]));
        assert!(!in_range.matches(&high, &[]));
        let unbounded = el("input", &[("type", "number"), ("value", "5")]);
        assert!(!in_range.matches(&unbounded, &[]));
        assert!(!out_of_range.matches(&unbounded, &[]));
    }

    #[test]
    fn parses_and_matches_attribute_flags_and_lang() {
        let insensitive = Selector::parse("input[type=\"Text\" i]").unwrap();
        assert!(insensitive.matches(&el("input", &[("type", "TEXT")]), &[]));
        assert!(insensitive.matches(&el("input", &[("type", "text")]), &[]));
        let sensitive = Selector::parse("input[type=Text]").unwrap();
        assert!(sensitive.matches(&el("input", &[("type", "Text")]), &[]));
        assert!(!sensitive.matches(&el("input", &[("type", "text")]), &[]));
        let explicit = Selector::parse("[data-x=Value s]").unwrap();
        assert!(explicit.matches(&el("div", &[("data-x", "Value")]), &[]));
        assert!(!explicit.matches(&el("div", &[("data-x", "value")]), &[]));
        assert!(Selector::parse("div[data-x~=\"Foo\" i]")
            .unwrap()
            .matches(&el("div", &[("data-x", "bar foo BAZ")]), &[]));
        assert!(Selector::parse("a[href^=\"HTTP\" i]")
            .unwrap()
            .matches(&el("a", &[("href", "http://x")]), &[]));
        assert!(Selector::parse("a[href$=\".PDF\" i]")
            .unwrap()
            .matches(&el("a", &[("href", "a.pdf")]), &[]));
        assert!(Selector::parse("a[href*=\"OK\" i]")
            .unwrap()
            .matches(&el("a", &[("href", "token")]), &[]));
        assert!(!Selector::parse("a[href*=\"OK\" i]")
            .unwrap()
            .matches(&el("a", &[("href", "nope")]), &[]));
        assert!(Selector::parse("[data-x=value q]").is_none());
        assert!(Selector::parse("[data-x=\"unterminated i]").is_none());

        assert!(Selector::parse("p:lang(fr)")
            .unwrap()
            .matches(&el("p", &[("lang", "FR")]), &[]));
        assert!(Selector::parse("p:lang(fr)")
            .unwrap()
            .matches(&el("p", &[("lang", "fr-CA")]), &[]));
        assert!(!Selector::parse("p:lang(fr)")
            .unwrap()
            .matches(&el("p", &[("lang", "en")]), &[]));
        assert!(Selector::parse("p:lang(en, fr)")
            .unwrap()
            .matches(&el("p", &[("lang", "fr")]), &[]));
        assert!(Selector::parse(":lang()").is_none());
        assert!(Selector::parse(":lang(en").is_none());

        let mut html_el = el("html", &[("lang", "en-GB")]);
        let mut div = el("div", &[]);
        div.children
            .push(HtmlNode::Element(el("p", &[("lang", "fr")])));
        div.children.push(HtmlNode::Element(el("p", &[])));
        html_el.children.push(HtmlNode::Element(div));
        let div_ref = match &html_el.children[0] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        let fr = match &div_ref.children[0] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        let inherited = match &div_ref.children[1] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        let ancestors = [&html_el, div_ref];
        assert!(Selector::parse("p:lang(fr)")
            .unwrap()
            .matches_tree(fr, &ancestors));
        assert!(Selector::parse("p:lang(en)")
            .unwrap()
            .matches_tree(inherited, &ancestors));
        assert!(!Selector::parse("p:lang(fr)")
            .unwrap()
            .matches_tree(inherited, &ancestors));
    }

    #[test]
    fn parses_and_matches_has_focus_within_and_placeholder_shown() {
        assert!(matches!(
            Selector::parse("div:has(span.mark)").unwrap().parts[0].pseudos[0],
            PseudoClass::Has { combinator: HasCombinator::Descendant, .. }
        ));
        assert!(matches!(
            Selector::parse("ul:has(> li.active)")
                .unwrap()
                .parts[0]
                .pseudos[0],
            PseudoClass::Has { combinator: HasCombinator::Child, .. }
        ));
        assert_eq!(
            Selector::parse("div:focus-within").unwrap().parts[0].pseudos[0],
            PseudoClass::FocusWithin
        );
        assert_eq!(
            Selector::parse("button:focus-visible")
                .unwrap()
                .parts[0]
                .pseudos[0],
            PseudoClass::FocusVisible
        );
        assert_eq!(
            Selector::parse("input:placeholder-shown")
                .unwrap()
                .parts[0]
                .pseudos[0],
            PseudoClass::PlaceholderShown
        );
        assert!(Selector::parse("div:has()").is_none());
        assert!(Selector::parse("div:has(+) ").is_none());

        let leaf = el("span", &[("class", "mark")]);
        let mut middle = el("section", &[]);
        middle.children.push(HtmlNode::Element(leaf));
        let mut outer = el("div", &[]);
        outer.children.push(HtmlNode::Element(middle));
        let has = Selector::parse("div:has(.mark)").unwrap();
        assert!(has.matches_tree(&outer, &[]));
        assert!(!has.matches_tree(&el("div", &[]), &[]));
        let direct = Selector::parse("div:has(> .mark)").unwrap();
        assert!(
            !direct.matches_tree(&outer, &[]),
            "the .mark is a grandchild, not a direct child"
        );
        let middle_ref = match &outer.children[0] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        assert!(Selector::parse("section:has(> .mark)")
            .unwrap()
            .matches_tree(middle_ref, &[&outer]));
        assert!(Selector::parse("div:has(.missing, .mark)")
            .unwrap()
            .matches_tree(&outer, &[]));

        let empty_input = el("input", &[("placeholder", "Name")]);
        assert!(Selector::parse("input:placeholder-shown")
            .unwrap()
            .matches(&empty_input, &[]));
        let filled_input = el(
            "input",
            &[("placeholder", "Email"), ("value", "a@b")],
        );
        assert!(!Selector::parse("input:placeholder-shown")
            .unwrap()
            .matches(&filled_input, &[]));
        let no_placeholder = el("input", &[]);
        assert!(!Selector::parse("input:placeholder-shown")
            .unwrap()
            .matches(&no_placeholder, &[]));
        let empty_textarea = el("textarea", &[("placeholder", "Note")]);
        assert!(Selector::parse("textarea:placeholder-shown")
            .unwrap()
            .matches(&empty_textarea, &[]));
    }

    #[test]
    fn has_relative_sibling_selectors_match_next_and_following_siblings() {
        assert!(matches!(
            Selector::parse("h2:has(+ p)").unwrap().parts[0].pseudos[0],
            PseudoClass::Has { combinator: HasCombinator::NextSibling, .. }
        ));
        assert!(matches!(
            Selector::parse("h2:has(~ .note)").unwrap().parts[0].pseudos[0],
            PseudoClass::Has { combinator: HasCombinator::SubsequentSibling, .. }
        ));
        let mut parent = el("div", &[]);
        parent
            .children
            .push(HtmlNode::Element(el("h2", &[])));
        parent
            .children
            .push(HtmlNode::Element(el("p", &[("class", "intro")])));
        parent
            .children
            .push(HtmlNode::Element(el("span", &[("class", "note")])));
        let h2_ref = match &parent.children[0] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        let p_ref = match &parent.children[1] {
            HtmlNode::Element(element) => element,
            _ => unreachable!(),
        };
        assert!(Selector::parse("h2:has(+ p.intro)")
            .unwrap()
            .matches_tree(h2_ref, &[&parent]));
        assert!(!Selector::parse("h2:has(+ span)")
            .unwrap()
            .matches_tree(h2_ref, &[&parent]));
        assert!(Selector::parse("h2:has(~ .note)")
            .unwrap()
            .matches_tree(h2_ref, &[&parent]));
        assert!(!Selector::parse("h2:has(~ .missing)")
            .unwrap()
            .matches_tree(h2_ref, &[&parent]));
        assert!(Selector::parse("p:has(~ .note)")
            .unwrap()
            .matches_tree(p_ref, &[&parent]));

        use crate::dom::Dom;
        let dom = Dom::parse(
            "<div><h2 id=\"h\"></h2><p id=\"p\" class=\"intro\"></p><span id=\"s\" class=\"note\"></span></div>",
        );
        let h_id = dom.get_element_by_id("h").unwrap();
        assert!(dom.matches(h_id, "h2:has(+ p.intro)"));
        assert!(dom.matches(h_id, "h2:has(~ .note)"));
        assert!(!dom.matches(h_id, "h2:has(+ span)"));
        assert!(!dom.matches(h_id, "h2:has(~ .missing)"));
    }

    #[test]
    fn focus_within_and_has_follow_the_live_dom() {
        use crate::dom::Dom;
        let mut dom = Dom::parse(
            "<div id=\"box\"><input id=\"field\" placeholder=\"Name\"></div>\
             <div id=\"other\"><input id=\"filled\" placeholder=\"Email\" value=\"a@b\"></div>",
        );
        let box_id = dom.get_element_by_id("box").unwrap();
        let other_id = dom.get_element_by_id("other").unwrap();
        let field = dom.get_element_by_id("field").unwrap();
        let filled = dom.get_element_by_id("filled").unwrap();
        assert!(!dom.matches(box_id, ":focus-within"));
        assert!(dom.focus(field));
        assert!(dom.matches(box_id, ":focus-within"));
        assert!(dom.matches(field, ":focus-within"));
        assert!(!dom.matches(other_id, ":focus-within"));
        assert!(dom.matches(field, ":focus-visible"));
        assert!(dom.matches(field, ":placeholder-shown"));
        assert!(!dom.matches(filled, ":placeholder-shown"));
        assert!(dom.matches(box_id, "div:has(input)"));
        assert!(!dom.matches(box_id, "div:has(> span)"));
        assert!(dom.matches(other_id, "div:has(> input:not(:placeholder-shown))"));
    }

    #[test]
    fn unterminated_string_recovers_at_newline_and_keeps_later_rules() {
        // universal.css .disabled had stray quotes around none/0.5/grayscale(1);
        // a scanner that lets a quote run to EOF swallows every later rule and
        // linked stylesheet (the Manager page rendered unstyled, job 00000447).
        let sheet = StyleSheet::parse(
            ".bad { pointer-events: 'none;\n opacity: '0.5;\n filter: 'grayscale(1);\n }\n.after { color: blue; }",
        );
        assert!(
            sheet.rules.iter().any(|rule| rule
                .declarations
                .iter()
                .any(|d| d.property == "color" && d.value == "blue")),
            "a rule after an unterminated string is still parsed: {:?}",
            sheet.rules.len()
        );
        let inline = StyleSheet::parse(
            ".bad { background: url('x.png);\n color: red; }\n.two { color: green; }",
        );
        assert!(inline
            .rules
            .iter()
            .any(|rule| rule.declarations.iter().any(|d| d.value == "green")));
    }

    #[test]
    fn parses_keyframes_stops_and_webkit_prefix() {
        let sheet = StyleSheet::parse(
            "@keyframes spin { from { transform: scale(0.5); } 55% { opacity: .5; } \
             82%, to { transform: scale(1); } } \
             @-webkit-keyframes fade { 0% { opacity: 0 } 100% { opacity: 1 } } \
             @keyframes spin { to { transform: none } }",
        );
        assert_eq!(sheet.keyframes.len(), 3);
        let spin = &sheet.keyframes[0];
        assert_eq!(spin.name, "spin");
        assert_eq!(
            spin.frames.iter().map(|frame| frame.offset).collect::<Vec<_>>(),
            vec![0, 5500, 8200, 10000]
        );
        assert_eq!(spin.frames[0].declarations[0].property, "transform");
        assert_eq!(spin.frames[0].declarations[0].value, "scale(0.5)");
        assert_eq!(sheet.keyframes[1].name, "fade");
        assert_eq!(sheet.keyframes[1].frames[0].offset, 0);
        assert_eq!(sheet.keyframes[1].frames[1].offset, 10000);
        assert_eq!(sheet.keyframes[2].frames[0].offset, 10000);
        assert_eq!(
            sheet.for_viewport(800, 600).keyframes.len(),
            3,
            "viewport filtering keeps @keyframes"
        );
    }

    #[test]
    fn rule_index_lists_candidates_by_rightmost_compound() {
        let sheet = StyleSheet::parse(
            "#x { color: red } .a { color: blue } .a.b { color: green } \
             div { color: black } div span { color: gray } [data-x] { color: red }",
        );
        assert_eq!(
            sheet.candidate_rule_indices(Some("x"), None, "div"),
            vec![0, 3, 5]
        );
        assert_eq!(
            sheet.candidate_rule_indices(None, Some("a b"), "div"),
            vec![1, 2, 3, 5]
        );
        assert_eq!(
            sheet.candidate_rule_indices(None, None, "span"),
            vec![4, 5]
        );
    }

    #[test]
    fn escaped_attribute_selector_names_are_decoded_and_collected() {
        let sheet = StyleSheet::parse(
            ".a[data\\-mode=\"x\"] { color: red } [data-\\6d ode] { color: blue } \
             :not([aria-live]) { color: green } div:has([data-flag]) { color: black }",
        );
        let names = sheet.attribute_selector_names();
        assert!(names.contains("data-mode"), "backslash and hex escapes decode to the real name: {names:?}");
        assert!(names.contains("aria-live"), "names inside :not() are collected");
        assert!(names.contains("data-flag"), "names inside :has() are collected");

        let root = el("html", &[]);
        let target = el("div", &[("data-mode", "x")]);
        let dash = Selector::parse("[data\\-mode=\"x\"]").expect("escaped selector parses");
        assert!(dash.matches_tree(&target, &[&root]), "[data\\-mode=\"x\"] matches data-mode=x");
        let hex = Selector::parse("[data-\\6d ode]").expect("hex escape selector parses");
        assert!(hex.matches_tree(&target, &[&root]), "[data-\\6d ode] matches data-mode");
    }
}
