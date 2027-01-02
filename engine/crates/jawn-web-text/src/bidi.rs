//! A compact Unicode bidirectional-text subset (UAX #9) for the text stack.
//!
//! Layout paints a text run in logical order today. This module is the seam
//! for mixed-direction text: `paragraph_direction` finds the first strong
//! character, `resolve` assigns an embedding level to every visible character
//! (explicit LRE/RLE/LRO/RLO/LRI/RLI/FSI/PDI/PDF embeddings, weak number
//! handling and neutral resolution) and `visual_runs` applies rule L2 so a
//! renderer can paint runs left to right, reversing odd-level runs.
//!
//! The subset is dependency-free and covers the Latin, Hebrew and Arabic
//! ranges plus the bidi controls. Shaping and glyph coverage for the RTL
//! scripts plug in behind the text seam.

/// The paragraph's base direction.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Direction {
    Ltr,
    Rtl,
}

/// CSS `unicode-bidi` values for one block or text run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum UnicodeBidi {
    Normal,
    Embed,
    Isolate,
    BidiOverride,
    IsolateOverride,
    Plaintext,
}

/// One visible run in visual (left-to-right) order.
///
/// `start`/`end` are byte offsets into the original text and always name a
/// contiguous logical substring. `reversed` is true when the renderer paints
/// the run's characters right to left (odd embedding level).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VisualRun {
    pub start: usize,
    pub end: usize,
    pub level: u8,
    pub reversed: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Class {
    L,
    R,
    En,
    An,
    Neutral,
}

#[derive(Debug, Clone, Copy)]
struct Entry {
    byte: usize,
    len: usize,
    level: u8,
    override_dir: Option<Direction>,
    class: Class,
}

fn rtl_strong(ch: char) -> bool {
    matches!(
        ch as u32,
        0x0590..=0x05FF
            | 0x0600..=0x06FF
            | 0x0700..=0x074F
            | 0x0750..=0x077F
            | 0x08A0..=0x08FF
            | 0xFB1D..=0xFDFF
            | 0xFE70..=0xFEFF
            | 0x10800..=0x10FFF
    )
}

fn char_class(ch: char) -> Class {
    if rtl_strong(ch) {
        return Class::R;
    }
    if ch.is_ascii_digit() {
        return Class::En;
    }
    if matches!(ch as u32, 0x0660..=0x0669 | 0x06F0..=0x06F9) {
        return Class::An;
    }
    if ch.is_alphabetic() {
        return Class::L;
    }
    Class::Neutral
}

fn is_embedding_control(ch: char) -> bool {
    matches!(
        ch,
        '\u{202a}' | '\u{202b}' | '\u{202c}' | '\u{202d}' | '\u{202e}' | '\u{2066}' | '\u{2067}'
            | '\u{2068}' | '\u{2069}'
    )
}

/// The first strong direction in a slice, used by the paragraph heuristic and
/// by `FSI` (isolate) embeddings.
fn first_strong(chars: &[(usize, char)], from: usize) -> Option<Direction> {
    for &(_, ch) in &chars[from..] {
        if is_embedding_control(ch) {
            continue;
        }
        match char_class(ch) {
            Class::R => return Some(Direction::Rtl),
            Class::L => return Some(Direction::Ltr),
            _ => {}
        }
    }
    None
}

/// The paragraph's base direction: the first strong character decides, with
/// left-to-right as the default when there is none.
pub fn paragraph_direction(text: &str) -> Direction {
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    first_strong(&chars, 0).unwrap_or(Direction::Ltr)
}

fn next_greater_odd(level: u8) -> u8 {
    if level % 2 == 0 {
        level + 1
    } else {
        level + 2
    }
}

fn next_greater_even(level: u8) -> u8 {
    if level % 2 == 0 {
        level + 2
    } else {
        level + 1
    }
}

/// Assign embedding levels to the visible characters of `text` (in logical
/// order) under `base`.
fn resolve(text: &str, base: Direction, force: Option<Direction>) -> Vec<Entry> {
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    let base_level = if base == Direction::Rtl { 1 } else { 0 };
    let mut stack: Vec<(u8, Option<Direction>)> = vec![(base_level, None)];
    let mut entries: Vec<Entry> = Vec::new();

    for (index, &(byte, ch)) in chars.iter().enumerate() {
        let (level, override_dir) = *stack.last().unwrap();
        match ch {
            '\u{202a}' => {
                let next = next_greater_even(level).min(125);
                stack.push((next, None));
            }
            '\u{202b}' => {
                let next = next_greater_odd(level).min(125);
                stack.push((next, None));
            }
            '\u{202d}' => {
                let next = next_greater_even(level).min(125);
                stack.push((next, Some(Direction::Ltr)));
            }
            '\u{202e}' => {
                let next = next_greater_odd(level).min(125);
                stack.push((next, Some(Direction::Rtl)));
            }
            '\u{2066}' => {
                let next = next_greater_even(level).min(125);
                stack.push((next, None));
            }
            '\u{2067}' => {
                let next = next_greater_odd(level).min(125);
                stack.push((next, None));
            }
            '\u{2068}' => {
                let direction = first_strong(&chars, index + 1).unwrap_or(base);
                let next = if direction == Direction::Rtl {
                    next_greater_odd(level)
                } else {
                    next_greater_even(level)
                }
                .min(125);
                stack.push((next, None));
            }
            '\u{202c}' | '\u{2069}' => {
                if stack.len() > 1 {
                    stack.pop();
                }
            }
            _ => {
                entries.push(Entry {
                    byte,
                    len: ch.len_utf8(),
                    level: if force.is_some() { base_level } else { level },
                    override_dir: force.or(override_dir),
                    class: char_class(ch),
                });
            }
        }
    }

    // Overrides force all visible characters to the override direction.
    for entry in &mut entries {
        entry.class = match entry.override_dir {
            Some(Direction::Ltr) => Class::L,
            Some(Direction::Rtl) => Class::R,
            None => entry.class,
        };
    }

    // W7: a European number after a strong L becomes L.
    let mut last_strong = match base {
        Direction::Ltr => Class::L,
        Direction::Rtl => Class::R,
    };
    for entry in &mut entries {
        match entry.class {
            Class::En => {
                if last_strong == Class::L {
                    entry.class = Class::L;
                }
            }
            Class::L | Class::R => last_strong = entry.class,
            Class::An => last_strong = Class::R,
            Class::Neutral => {}
        }
    }

    // N1/N2: a neutral run takes a shared strong direction on both sides,
    // otherwise the embedding direction.
    let mut index = 0;
    while index < entries.len() {
        if entries[index].class != Class::Neutral {
            index += 1;
            continue;
        }
        let start = index;
        while index < entries.len() && entries[index].class == Class::Neutral {
            index += 1;
        }
        let before = if start > 0 {
            Some(match entries[start - 1].class {
                Class::L => Class::L,
                Class::R | Class::En | Class::An | Class::Neutral => Class::R,
            })
        } else {
            None
        };
        let after = if index < entries.len() {
            Some(match entries[index].class {
                Class::L => Class::L,
                Class::R | Class::En | Class::An | Class::Neutral => Class::R,
            })
        } else {
            None
        };
        let resolved = match (before, after) {
            (Some(Class::L), Some(Class::L)) => Class::L,
            (Some(Class::R), Some(Class::R)) => Class::R,
            _ => {
                if entries[start].level % 2 == 0 {
                    Class::L
                } else {
                    Class::R
                }
            }
        };
        for entry in &mut entries[start..index] {
            entry.class = resolved;
        }
    }

    // I1/I2: raise each character's level above its embedding level.
    for entry in &mut entries {
        entry.level = match (entry.level % 2 == 0, entry.class) {
            (true, Class::L) => entry.level,
            (true, Class::R) => (entry.level + 1).min(126),
            (true, Class::En) | (true, Class::An) => (entry.level + 2).min(126),
            (false, Class::R) => entry.level,
            (false, Class::L) | (false, Class::En) | (false, Class::An) => {
                (entry.level + 1).min(126)
            }
            (_, Class::Neutral) => entry.level,
        };
    }

    entries
}

/// Resolve `text` into visual runs under `base`: runs are in painting order
/// (left to right) and an odd-level run is flagged `reversed` so its logical
/// characters are painted right to left.
pub fn visual_runs(text: &str, base: Direction) -> Vec<VisualRun> {
    visual_runs_from_entries(resolve(text, base, None))
}

/// Visual runs for CSS `unicode-bidi`: `plaintext` picks the base from the
/// first strong character, and the override modes force every character to
/// the base direction.
pub fn visual_runs_with(text: &str, base: Direction, unicode_bidi: UnicodeBidi) -> Vec<VisualRun> {
    match unicode_bidi {
        UnicodeBidi::Normal | UnicodeBidi::Embed | UnicodeBidi::Isolate => {
            visual_runs(text, base)
        }
        UnicodeBidi::Plaintext => visual_runs(text, paragraph_direction(text)),
        UnicodeBidi::BidiOverride | UnicodeBidi::IsolateOverride => {
            visual_runs_from_entries(resolve(text, base, Some(base)))
        }
    }
}

fn visual_runs_from_entries(entries: Vec<Entry>) -> Vec<VisualRun> {
    let count = entries.len();
    if count == 0 {
        return Vec::new();
    }
    let mut order: Vec<usize> = (0..count).collect();
    let max_level = entries.iter().map(|entry| entry.level).max().unwrap_or(0);
    if let Some(min_odd) = entries
        .iter()
        .map(|entry| entry.level)
        .filter(|level| level % 2 == 1)
        .min()
    {
        let mut level = max_level;
        while level >= min_odd {
            let mut start = 0;
            while start < count {
                if entries[order[start]].level < level {
                    start += 1;
                    continue;
                }
                let mut end = start + 1;
                while end < count && entries[order[end]].level >= level {
                    end += 1;
                }
                order[start..end].reverse();
                start = end;
            }
            if level == 0 {
                break;
            }
            level -= 1;
        }
    }

    let mut runs = Vec::new();
    let mut index = 0;
    while index < count {
        let first = order[index];
        if index + 1 < count && order[index + 1] == first + 1 {
            let mut end = index + 1;
            while end + 1 < count && order[end + 1] == order[end] + 1 {
                end += 1;
            }
            let last = order[end];
            runs.push(VisualRun {
                start: entries[first].byte,
                end: entries[last].byte + entries[last].len,
                level: entries[first].level,
                reversed: false,
            });
            index = end + 1;
        } else if index + 1 < count && order[index + 1] + 1 == first {
            let mut end = index + 1;
            while end + 1 < count && order[end + 1] + 1 == order[end] {
                end += 1;
            }
            let low = order[end];
            let high = first;
            runs.push(VisualRun {
                start: entries[low].byte,
                end: entries[high].byte + entries[high].len,
                level: entries[low].level,
                reversed: true,
            });
            index = end + 1;
        } else {
            runs.push(VisualRun {
                start: entries[first].byte,
                end: entries[first].byte + entries[first].len,
                level: entries[first].level,
                reversed: false,
            });
            index += 1;
        }
    }
    runs
}

#[cfg(test)]
mod tests {
    use super::*;

    fn slices<'a>(text: &'a str, runs: &[VisualRun]) -> Vec<(&'a str, bool, u8)> {
        runs.iter()
            .map(|run| (&text[run.start..run.end], run.reversed, run.level))
            .collect()
    }

    #[test]
    fn bidi_detects_paragraph_direction_and_strong_runs() {
        assert_eq!(paragraph_direction("hello"), Direction::Ltr);
        assert_eq!(paragraph_direction("123 456"), Direction::Ltr);
        assert_eq!(paragraph_direction("hello שלום"), Direction::Ltr);
        assert_eq!(paragraph_direction("שלום hello"), Direction::Rtl);
        assert_eq!(paragraph_direction("مرحبا"), Direction::Rtl);

        let latin = visual_runs("abc", Direction::Ltr);
        assert_eq!(slices("abc", &latin), vec![("abc", false, 0)]);

        let hebrew = visual_runs("שלום", Direction::Rtl);
        assert_eq!(slices("שלום", &hebrew), vec![("שלום", true, 1)]);

        let mixed = visual_runs("abc שלום", Direction::Ltr);
        assert_eq!(
            slices("abc שלום", &mixed),
            vec![("abc ", false, 0), ("שלום", true, 1)]
        );

        let rtl_mixed = visual_runs("שלום abc", Direction::Rtl);
        assert_eq!(
            slices("שלום abc", &rtl_mixed),
            vec![("abc", false, 2), ("שלום ", true, 1)]
        );
    }

    #[test]
    fn bidi_reorders_rtl_numbers_and_explicit_embeddings() {
        let text = "אב 123 גד";
        let runs = visual_runs(text, Direction::Rtl);
        assert_eq!(
            slices(text, &runs),
            vec![
                (" גד", true, 1),
                ("123", false, 2),
                ("אב ", true, 1),
            ]
        );

        let overridden = "\u{202e}abc\u{202c}";
        let runs = visual_runs(overridden, Direction::Ltr);
        assert_eq!(slices(overridden, &runs), vec![("abc", true, 1)]);

        let isolated = "a \u{2067}שלום\u{2069} b";
        let runs = visual_runs(isolated, Direction::Ltr);
        assert_eq!(
            slices(isolated, &runs),
            vec![("a ", false, 0), ("שלום", true, 1), (" b", false, 0)]
        );
    }

    #[test]
    fn visual_runs_with_plaintext_and_overrides() {
        let plain = visual_runs_with("שלום hello", Direction::Ltr, UnicodeBidi::Plaintext);
        assert!(plain.iter().any(|run| run.reversed), "RTL run is reversed");
        let over = visual_runs_with("abc", Direction::Rtl, UnicodeBidi::BidiOverride);
        assert_eq!(over.len(), 1);
        assert!(over[0].reversed, "rtl override reverses the run");
        assert_eq!((over[0].start, over[0].end), (0, 3));
        let ltr = visual_runs_with("abc", Direction::Rtl, UnicodeBidi::Normal);
        assert!(!ltr[0].reversed, "normal uses logical LTR run");
    }
}
