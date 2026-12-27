//! A small dependency-free regular-expression engine for `jawnjs` (A4.6).
//!
//! The house shims use regex literals in a few places (`String.replace` with a
//! character-class pattern and a callback, header token validation). This module
//! compiles that subset — literals, `.`, character classes and ranges, the
//! `\d \w \s` shorthands, groups/alternation, greedy and lazy quantifiers, the
//! `^`/`$` anchors and the `g i m s` flags — and finds matches with a
//! bounded backtracking matcher. It is deliberately pure Rust with no external
//! regex crate so `jawnjs` stays dependency-free.

/// Regular-expression flags.
#[derive(Clone, Copy, Debug, Default)]
pub struct Flags {
    pub global: bool,
    pub ignore_case: bool,
    pub multiline: bool,
    pub dot_all: bool,
    pub sticky: bool,
}

impl Flags {
    fn parse(text: &str) -> Result<Flags, String> {
        let mut flags = Flags::default();
        for ch in text.chars() {
            match ch {
                'g' => flags.global = true,
                'i' => flags.ignore_case = true,
                'm' => flags.multiline = true,
                's' => flags.dot_all = true,
                'y' => flags.sticky = true,
                'u' => {}
                other => return Err(format!("invalid regex flag '{other}'")),
            }
        }
        Ok(flags)
    }
}

/// One item inside a character class.
#[derive(Clone, Debug)]
enum ClassAtom {
    Range(char, char),
    Digit,
    NotDigit,
    Word,
    NotWord,
    Space,
    NotSpace,
}

#[derive(Clone, Debug)]
enum Node {
    Empty,
    Literal(char),
    Any,
    Class {
        negated: bool,
        atoms: Vec<ClassAtom>,
    },
    Start,
    End,
    Group(Box<Node>, Option<usize>),
    Seq(Vec<Node>),
    Alt(Vec<Node>),
    Repeat {
        node: Box<Node>,
        min: usize,
        max: Option<usize>,
        greedy: bool,
    },
    Lookahead(Box<Node>, bool),
}

/// A compiled regular expression.
#[derive(Clone, Debug)]
pub struct Regex {
    source: String,
    flags: Flags,
    root: Node,
    captures: usize,
}

/// One match, in character offsets.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Match {
    pub start: usize,
    pub end: usize,
    pub groups: Vec<Option<(usize, usize)>>,
}

impl Match {
    /// The matched text for group 0, or a numbered capture group.
    pub fn group_text(&self, chars: &[char], group: usize) -> Option<String> {
        let (start, end) = if group == 0 {
            (self.start, self.end)
        } else {
            match self.groups.get(group - 1).copied().flatten() {
                Some(pair) => pair,
                None => return None,
            }
        };
        Some(chars[start..end].iter().collect())
    }
}

impl Regex {
    /// Compile a pattern and its flags, returning a syntax error on failure.
    pub fn compile(source: &str, flags: &str) -> Result<Regex, String> {
        let flags = Flags::parse(flags)?;
        let chars: Vec<char> = source.chars().collect();
        let mut parser = PatternParser {
            chars: &chars,
            pos: 0,
            groups: 0,
        };
        let root = parser.parse_alt()?;
        if parser.pos != chars.len() {
            return Err(format!("unexpected '{}' in pattern", chars[parser.pos]));
        }
        Ok(Regex {
            source: source.to_string(),
            flags,
            root,
            captures: parser.groups,
        })
    }

    pub fn source(&self) -> &str {
        &self.source
    }

    pub fn flags(&self) -> Flags {
        self.flags
    }

    pub fn is_global(&self) -> bool {
        self.flags.global
    }

    pub fn is_ignore_case(&self) -> bool {
        self.flags.ignore_case
    }

    pub fn is_multiline(&self) -> bool {
        self.flags.multiline
    }

    pub fn is_sticky(&self) -> bool {
        self.flags.sticky
    }

    /// Does the pattern match anywhere in `text`?
    pub fn is_match(&self, text: &str) -> bool {
        let chars: Vec<char> = text.chars().collect();
        self.find_from(&chars, 0).is_some()
    }

    /// Find the leftmost match at or after character offset `start`.
    pub fn find_from(&self, chars: &[char], start: usize) -> Option<Match> {
        let mut pos = start.min(chars.len());
        loop {
            let empty = vec![None; self.captures];
            let mut matcher = Matcher {
                chars,
                flags: self.flags,
                steps: 0,
                limit: 200_000,
            };
            if let Some((end, groups)) = matcher
                .match_node_all(&self.root, pos, &empty)
                .into_iter()
                .next()
            {
                return Some(Match {
                    start: pos,
                    end,
                    groups,
                });
            }
            if pos >= chars.len() {
                return None;
            }
            pos += 1;
        }
    }

    /// All non-overlapping matches in `text` (from the start).
    pub fn find_all(&self, text: &str) -> Vec<Match> {
        let chars: Vec<char> = text.chars().collect();
        let mut out = Vec::new();
        let mut pos = 0usize;
        while pos <= chars.len() {
            let Some(found) = self.find_from(&chars, pos) else {
                break;
            };
            let next = if found.end == found.start {
                found.end + 1
            } else {
                found.end
            };
            out.push(found);
            pos = next;
        }
        out
    }
}

struct PatternParser<'a> {
    chars: &'a [char],
    pos: usize,
    groups: usize,
}

impl<'a> PatternParser<'a> {
    fn peek(&self) -> Option<char> {
        self.chars.get(self.pos).copied()
    }

    fn bump(&mut self) -> Option<char> {
        let ch = self.peek()?;
        self.pos += 1;
        Some(ch)
    }

    fn eat(&mut self, wanted: char) -> bool {
        if self.peek() == Some(wanted) {
            self.pos += 1;
            true
        } else {
            false
        }
    }

    fn parse_alt(&mut self) -> Result<Node, String> {
        let mut alts = vec![self.parse_seq()?];
        while self.eat('|') {
            alts.push(self.parse_seq()?);
        }
        if alts.len() == 1 {
            Ok(alts.pop().unwrap())
        } else {
            Ok(Node::Alt(alts))
        }
    }

    fn parse_seq(&mut self) -> Result<Node, String> {
        let mut nodes = Vec::new();
        while let Some(ch) = self.peek() {
            if ch == ')' || ch == '|' {
                break;
            }
            let atom = self.parse_atom()?;
            nodes.push(self.parse_quantifier(atom)?);
        }
        if nodes.is_empty() {
            Ok(Node::Empty)
        } else if nodes.len() == 1 {
            Ok(nodes.pop().unwrap())
        } else {
            Ok(Node::Seq(nodes))
        }
    }

    fn parse_atom(&mut self) -> Result<Node, String> {
        let Some(ch) = self.bump() else {
            return Err("unexpected end of regex".to_string());
        };
        match ch {
            '(' => {
                let mut index = None;
                let mut lookahead: Option<bool> = None;
                if self.peek() == Some('?') {
                    self.pos += 1;
                    match self.peek() {
                        Some(':') => {
                            self.pos += 1;
                        }
                        Some('=') => {
                            self.pos += 1;
                            lookahead = Some(false);
                        }
                        Some('!') => {
                            self.pos += 1;
                            lookahead = Some(true);
                        }
                        other => {
                            return Err(format!(
                                "unsupported group prefix '(?{}",
                                other.unwrap_or(' ')
                            ))
                        }
                    }
                } else {
                    index = Some(self.groups + 1);
                    self.groups += 1;
                }
                let inner = self.parse_alt()?;
                if !self.eat(')') {
                    return Err("unclosed group in regex".to_string());
                }
                if let Some(negative) = lookahead {
                    Ok(Node::Lookahead(Box::new(inner), negative))
                } else {
                    Ok(Node::Group(Box::new(inner), index))
                }
            }
            '[' => self.parse_class(),
            '.' => Ok(Node::Any),
            '^' => Ok(Node::Start),
            '$' => Ok(Node::End),
            '\\' => self.parse_escape_node(),
            '*' | '+' | '?' => Err(format!("nothing to repeat before '{ch}'")),
            other => Ok(Node::Literal(other)),
        }
    }

    fn parse_escape_node(&mut self) -> Result<Node, String> {
        let Some(ch) = self.bump() else {
            return Err("trailing backslash in regex".to_string());
        };
        match ch {
            'd' => Ok(Node::Class {
                negated: false,
                atoms: vec![ClassAtom::Digit],
            }),
            'D' => Ok(Node::Class {
                negated: false,
                atoms: vec![ClassAtom::NotDigit],
            }),
            'w' => Ok(Node::Class {
                negated: false,
                atoms: vec![ClassAtom::Word],
            }),
            'W' => Ok(Node::Class {
                negated: false,
                atoms: vec![ClassAtom::NotWord],
            }),
            's' => Ok(Node::Class {
                negated: false,
                atoms: vec![ClassAtom::Space],
            }),
            'S' => Ok(Node::Class {
                negated: false,
                atoms: vec![ClassAtom::NotSpace],
            }),
            'n' => Ok(Node::Literal('\n')),
            'r' => Ok(Node::Literal('\r')),
            't' => Ok(Node::Literal('\t')),
            'f' => Ok(Node::Literal('\u{0C}')),
            'v' => Ok(Node::Literal('\u{0B}')),
            '0' => Ok(Node::Literal('\0')),
            'x' => Ok(Node::Literal(self.parse_hex_escape(2)?)),
            'u' => Ok(Node::Literal(self.parse_hex_escape(4)?)),
            'b' => Ok(Node::Empty), // word boundary is relaxed in this subset
            other => Ok(Node::Literal(other)),
        }
    }

    fn parse_class(&mut self) -> Result<Node, String> {
        let negated = self.eat('^');
        let mut atoms = Vec::new();
        let mut first = true;
        loop {
            let Some(ch) = self.peek() else {
                return Err("unclosed character class in regex".to_string());
            };
            if ch == ']' && !first {
                self.pos += 1;
                break;
            }
            first = false;
            let start = self.bump().unwrap();
            if start == ']' {
                // Literal `]` at the start of a class.
                atoms.push(ClassAtom::Range(']', ']'));
                continue;
            }
            let atom = if start == '\\' {
                self.parse_class_escape()?
            } else {
                ClassAtom::Range(start, start)
            };
            if let ClassAtom::Range(low, high) = atom {
                if low == high && self.peek() == Some('-') {
                    // Look ahead for `low-high`.
                    let save = self.pos;
                    self.pos += 1;
                    match self.peek() {
                        Some(']') | None => {
                            self.pos = save;
                            atoms.push(ClassAtom::Range(low, high));
                        }
                        Some('\\') => {
                            self.pos += 1;
                            match self.parse_class_escape()? {
                                ClassAtom::Range(_, end) => {
                                    atoms.push(ClassAtom::Range(low, end));
                                }
                                other => {
                                    atoms.push(ClassAtom::Range(low, high));
                                    atoms.push(other);
                                }
                            }
                        }
                        Some(end) => {
                            self.pos += 1;
                            atoms.push(ClassAtom::Range(low, end));
                        }
                    }
                    continue;
                }
            }
            atoms.push(atom);
        }
        Ok(Node::Class { negated, atoms })
    }

    fn parse_class_escape(&mut self) -> Result<ClassAtom, String> {
        let Some(ch) = self.bump() else {
            return Err("trailing backslash in character class".to_string());
        };
        Ok(match ch {
            'd' => ClassAtom::Digit,
            'D' => ClassAtom::NotDigit,
            'w' => ClassAtom::Word,
            'W' => ClassAtom::NotWord,
            's' => ClassAtom::Space,
            'S' => ClassAtom::NotSpace,
            'n' => ClassAtom::Range('\n', '\n'),
            'r' => ClassAtom::Range('\r', '\r'),
            't' => ClassAtom::Range('\t', '\t'),
            'f' => ClassAtom::Range('\u{0C}', '\u{0C}'),
            'v' => ClassAtom::Range('\u{0B}', '\u{0B}'),
            'b' => ClassAtom::Range('\u{08}', '\u{08}'),
            '0' => ClassAtom::Range('\0', '\0'),
            'x' => {
                let ch = self.parse_hex_escape(2)?;
                ClassAtom::Range(ch, ch)
            }
            'u' => {
                let ch = self.parse_hex_escape(4)?;
                ClassAtom::Range(ch, ch)
            }
            other => ClassAtom::Range(other, other),
        })
    }

    fn parse_hex_escape(&mut self, digits: usize) -> Result<char, String> {
        let mut value = 0u32;
        for _ in 0..digits {
            let Some(ch) = self.bump() else {
                return Err("truncated escape in regex".to_string());
            };
            let Some(digit) = ch.to_digit(16) else {
                return Err(format!("invalid hex escape digit '{ch}' in regex"));
            };
            value = value * 16 + digit;
        }
        char::from_u32(value).ok_or_else(|| "invalid code point in regex escape".to_string())
    }

    fn parse_quantifier(&mut self, atom: Node) -> Result<Node, String> {
        let (min, max) = match self.peek() {
            Some('*') => {
                self.pos += 1;
                (0, None)
            }
            Some('+') => {
                self.pos += 1;
                (1, None)
            }
            Some('?') => {
                self.pos += 1;
                (0, Some(1))
            }
            Some('{') => {
                let save = self.pos;
                match self.parse_brace_quantifier() {
                    Some(bounds) => bounds,
                    None => {
                        self.pos = save;
                        return Ok(atom);
                    }
                }
            }
            _ => return Ok(atom),
        };
        let greedy = !self.eat('?');
        Ok(Node::Repeat {
            node: Box::new(atom),
            min,
            max,
            greedy,
        })
    }

    fn parse_brace_quantifier(&mut self) -> Option<(usize, Option<usize>)> {
        self.pos += 1; // '{'
        let min = self.parse_digits()?;
        if self.eat('}') {
            return Some((min, Some(min)));
        }
        if !self.eat(',') {
            return None;
        }
        if self.eat('}') {
            return Some((min, None));
        }
        let max = self.parse_digits()?;
        if self.eat('}') {
            Some((min, Some(max)))
        } else {
            None
        }
    }

    fn parse_digits(&mut self) -> Option<usize> {
        let start = self.pos;
        let mut value = 0usize;
        while let Some(ch) = self.peek() {
            if let Some(digit) = ch.to_digit(10) {
                value = value.checked_mul(10)?.checked_add(digit as usize)?;
                self.pos += 1;
            } else {
                break;
            }
        }
        if self.pos == start {
            None
        } else {
            Some(value)
        }
    }
}

type Caps = Vec<Option<(usize, usize)>>;

struct Matcher<'a> {
    chars: &'a [char],
    flags: Flags,
    steps: usize,
    limit: usize,
}

/// JS line terminators (LF, CR, LS, PS): `^`/`$` in multiline mode and `.`
/// (without `s`) treat every one of them as a line break.
fn is_line_terminator(ch: char) -> bool {
    matches!(ch, '\n' | '\r' | '\u{2028}' | '\u{2029}')
}

impl<'a> Matcher<'a> {
    fn tick(&mut self) -> bool {
        self.steps += 1;
        self.steps <= self.limit
    }

    fn char_eq(&self, expected: char, actual: char) -> bool {
        if self.flags.ignore_case {
            expected.to_lowercase().eq(actual.to_lowercase())
        } else {
            expected == actual
        }
    }

    fn match_node_all(&mut self, node: &Node, pos: usize, caps: &Caps) -> Vec<(usize, Caps)> {
        if !self.tick() {
            return Vec::new();
        }
        match node {
            Node::Empty => vec![(pos, caps.clone())],
            Node::Literal(expected) => {
                if pos < self.chars.len() && self.char_eq(*expected, self.chars[pos]) {
                    vec![(pos + 1, caps.clone())]
                } else {
                    Vec::new()
                }
            }
            Node::Any => {
                if pos < self.chars.len()
                    && (self.flags.dot_all || !is_line_terminator(self.chars[pos]))
                {
                    vec![(pos + 1, caps.clone())]
                } else {
                    Vec::new()
                }
            }
            Node::Class { negated, atoms } => {
                if pos < self.chars.len()
                    && class_matches(*negated, atoms, self.chars[pos], self.flags.ignore_case)
                {
                    vec![(pos + 1, caps.clone())]
                } else {
                    Vec::new()
                }
            }
            Node::Start => {
                // In multiline mode `^` follows any JS line terminator, \r\n
                // included: jQuery's header parser (/^(.*?): ...$/gm) relies on
                // it over CRLF HTTP headers (job 00000483).
                let ok = pos == 0
                    || (self.flags.multiline
                        && pos > 0
                        && is_line_terminator(self.chars[pos - 1]));
                if ok {
                    vec![(pos, caps.clone())]
                } else {
                    Vec::new()
                }
            }
            Node::End => {
                let ok = pos == self.chars.len()
                    || (self.flags.multiline
                        && pos < self.chars.len()
                        && is_line_terminator(self.chars[pos]));
                if ok {
                    vec![(pos, caps.clone())]
                } else {
                    Vec::new()
                }
            }
            Node::Group(inner, index) => {
                let start = pos;
                let mut out = Vec::new();
                for (end, mut next) in self.match_node_all(inner, pos, caps) {
                    if let Some(slot) = index {
                        if *slot >= 1 && *slot <= next.len() {
                            next[*slot - 1] = Some((start, end));
                        }
                    }
                    out.push((end, next));
                }
                out
            }
            Node::Alt(alts) => {
                let mut out = Vec::new();
                for alt in alts {
                    out.extend(self.match_node_all(alt, pos, caps));
                }
                out
            }
            Node::Seq(nodes) => self.match_seq_all(nodes, pos, caps),
            Node::Lookahead(inner, negative) => {
                let found = self.match_node_all(inner, pos, caps).into_iter().next();
                if *negative {
                    if found.is_none() {
                        vec![(pos, caps.clone())]
                    } else {
                        Vec::new()
                    }
                } else {
                    match found {
                        Some((_, next_caps)) => vec![(pos, next_caps)],
                        None => Vec::new(),
                    }
                }
            }
            Node::Repeat {
                node,
                min,
                max,
                greedy,
            } => self.match_repeat_all(node, *min, *max, *greedy, pos, caps, 0),
        }
    }

    fn match_seq_all(&mut self, nodes: &[Node], pos: usize, caps: &Caps) -> Vec<(usize, Caps)> {
        if nodes.is_empty() {
            return vec![(pos, caps.clone())];
        }
        let mut out = Vec::new();
        for (next_pos, next_caps) in self.match_node_all(&nodes[0], pos, caps) {
            if !self.tick() {
                break;
            }
            out.extend(self.match_seq_all(&nodes[1..], next_pos, &next_caps));
        }
        out
    }

    #[allow(clippy::too_many_arguments)]
    fn match_repeat_all(
        &mut self,
        node: &Node,
        min: usize,
        max: Option<usize>,
        greedy: bool,
        pos: usize,
        caps: &Caps,
        count: usize,
    ) -> Vec<(usize, Caps)> {
        if !self.tick() {
            return Vec::new();
        }
        let mut out = Vec::new();
        let can_stop = count >= min;
        if can_stop && !greedy {
            out.push((pos, caps.clone()));
        }
        let can_more = max.map(|limit| count < limit).unwrap_or(true);
        if can_more {
            for (next_pos, next_caps) in self.match_node_all(node, pos, caps) {
                if next_pos == pos {
                    // Zero-width repetition: allow it only to satisfy the
                    // minimum, then stop so it cannot spin.
                    if count < min {
                        out.extend(self.match_repeat_all(
                            node,
                            min,
                            max,
                            greedy,
                            next_pos,
                            &next_caps,
                            count + 1,
                        ));
                    }
                    continue;
                }
                out.extend(self.match_repeat_all(
                    node,
                    min,
                    max,
                    greedy,
                    next_pos,
                    &next_caps,
                    count + 1,
                ));
            }
        }
        if can_stop && greedy {
            out.push((pos, caps.clone()));
        }
        out
    }
}

fn class_matches(negated: bool, atoms: &[ClassAtom], ch: char, ignore_case: bool) -> bool {
    let folded = if ignore_case {
        Some(ch.to_lowercase().next().unwrap_or(ch))
    } else {
        None
    };
    let hit = atoms.iter().any(|atom| atom_matches(atom, ch, folded));
    if negated {
        !hit
    } else {
        hit
    }
}

fn atom_matches(atom: &ClassAtom, ch: char, folded: Option<char>) -> bool {
    match atom {
        ClassAtom::Range(low, high) => {
            if *low <= ch && ch <= *high {
                return true;
            }
            if let Some(folded) = folded {
                let lo = low.to_lowercase().next().unwrap_or(*low);
                let hi = high.to_lowercase().next().unwrap_or(*high);
                return lo <= folded && folded <= hi;
            }
            false
        }
        ClassAtom::Digit => ch.is_ascii_digit(),
        ClassAtom::NotDigit => !ch.is_ascii_digit(),
        ClassAtom::Word => ch.is_ascii_alphanumeric() || ch == '_',
        ClassAtom::NotWord => !(ch.is_ascii_alphanumeric() || ch == '_'),
        ClassAtom::Space => ch.is_whitespace(),
        ClassAtom::NotSpace => !ch.is_whitespace(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn find(pattern: &str, flags: &str, text: &str) -> Option<String> {
        let regex = Regex::compile(pattern, flags).unwrap();
        let chars: Vec<char> = text.chars().collect();
        regex.find_from(&chars, 0).map(|m| match m.group_text(&chars, 0) {
            Some(text) => text,
            None => String::new(),
        })
    }

    #[test]
    fn multiline_anchors_accept_crlf_line_breaks() {
        // jQuery 3.6's response-header parser is /^(.*?):[ \t]*([^\r\n]*)$/gm
        // over CRLF headers; `$` before \r must match or every Ajax reply
        // without an explicit dataType falls back to text (job 00000483).
        let regex = Regex::compile(r"^(.*?):[ \t]*([^\r\n]*)$", "gm").unwrap();
        let chars: Vec<char> =
            "Server: BaseHTTP\r\nContent-Type: application/json\r\n"
                .chars()
                .collect();
        let first = regex.find_from(&chars, 0).expect("first header");
        assert_eq!(first.group_text(&chars, 1).as_deref(), Some("Server"));
        assert_eq!(first.group_text(&chars, 2).as_deref(), Some("BaseHTTP"));
        let second = regex.find_from(&chars, first.end).expect("second header");
        assert_eq!(
            second.group_text(&chars, 1).as_deref(),
            Some("Content-Type")
        );
        assert_eq!(
            second.group_text(&chars, 2).as_deref(),
            Some("application/json")
        );
        // `.` excludes \r like every other line terminator.
        assert_eq!(find("a.b", "", "a\rb"), None);
        assert_eq!(find("^b$", "m", "a\r\nb"), Some("b".to_string()));
    }

    #[test]
    fn literals_classes_ranges_and_flags() {
        assert_eq!(find("[A-Z]", "g", "abC"), Some("C".to_string()));
        assert_eq!(find("[A-Z]", "", "abc"), None);
        assert_eq!(find("[A-Z]", "gi", "abc"), Some("a".to_string()));
        assert_eq!(find("a.c", "", "xa-bc"), None);
        assert_eq!(find("a.c", "", "xaXc"), Some("aXc".to_string()));
        assert_eq!(find("[^0-9]", "", "123x"), Some("x".to_string()));
    }

    #[test]
    fn quantifiers_groups_and_alternation() {
        assert_eq!(find("a+", "", "baaa"), Some("aaa".to_string()));
        assert_eq!(find("ab|cd", "", "xxcd"), Some("cd".to_string()));
        let regex = Regex::compile("([a-z]+)-([0-9]+)", "").unwrap();
        let chars: Vec<char> = "id-42".chars().collect();
        let found = regex.find_from(&chars, 0).unwrap();
        assert_eq!(found.group_text(&chars, 0), Some("id-42".to_string()));
        assert_eq!(found.group_text(&chars, 1), Some("id".to_string()));
        assert_eq!(found.group_text(&chars, 2), Some("42".to_string()));
        assert_eq!(find("^ab$", "", "ab"), Some("ab".to_string()));
        assert_eq!(find("^ab$", "", "xab"), None);
    }

    #[test]
    fn global_find_all_advances_without_spinning() {
        let regex = Regex::compile("[A-Z]", "g").unwrap();
        let matches = regex.find_all("aBcDe");
        assert_eq!(matches.len(), 2);
        assert_eq!(matches[0].start, 1);
        assert_eq!(matches[1].start, 3);
        let empty = Regex::compile("a*", "g").unwrap();
        assert!(!empty.find_all("bbb").is_empty());
    }

    #[test]
    fn invalid_patterns_are_errors_not_panics() {
        assert!(Regex::compile("(abc", "").is_err());
        assert!(Regex::compile("[abc", "").is_err());
        assert!(Regex::compile("a{2", "").is_ok());
        assert!(Regex::compile("*a", "").is_err());
    }

    #[test]
    fn lookahead_assertions_and_escaped_classes() {
        assert_eq!(find("a(?=b)", "", "ab"), Some("a".to_string()));
        assert_eq!(find("a(?=b)", "", "ac"), None);
        assert_eq!(find("a(?!b)", "", "ac"), Some("a".to_string()));
        assert_eq!(find("a(?!b)", "", "ab"), None);
        assert_eq!(find("[\\x20\\t]+", "", "a \t b"), Some(" \t ".to_string()));
        assert_eq!(find("[^\\0-\\x7f]", "", "abc\u{e9}"), Some("\u{e9}".to_string()));
    }
}
