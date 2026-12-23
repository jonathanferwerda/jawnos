//! jawnos-grep: the fast, exactness-safe prefilter for JawnOS jawnos_grep.
//!
//! Perl owns the final regex match and the privacy filter. This helper reads
//! the tracked/untracked file list from git, scans files in parallel, and
//! streams every line that *might* match the pattern to stdout as
//! `path\0line\0text\n`.
//!
//! It derives a conservative superset condition from the Perl pattern: a
//! required literal (or OR of literals), a required ASCII byte class, or it
//! exits with status 3 so the caller runs the exact Perl scanner. It never
//! drops a line because a different regex engine disagreed with Perl. For
//! case-insensitive/class conditions, any line containing a non-ASCII byte is
//! always a candidate, since Perl's Unicode folding (for example `/k/i`
//! matching the Kelvin sign) is broader than byte-level search.

use std::env;
use std::ffi::{OsStr, OsString};
use std::fs::File;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::process::Command;

#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;

use memchr::memmem::Finder;
use rayon::prelude::*;

const EXIT_UNSUPPORTED: i32 = 3;
const EXIT_USAGE: i32 = 2;
const EXIT_SEARCH: i32 = 4;
const BATCH_FILES: usize = 256;

#[cfg(unix)]
fn os_bytes(s: &OsStr) -> Vec<u8> {
    s.as_bytes().to_vec()
}

#[cfg(not(unix))]
fn os_bytes(s: &OsStr) -> Vec<u8> {
    s.to_string_lossy().as_bytes().to_vec()
}

#[cfg(unix)]
fn path_from_root(root: &Path, rel: &[u8]) -> PathBuf {
    root.join(OsStr::from_bytes(rel))
}

#[cfg(not(unix))]
fn path_from_root(root: &Path, rel: &[u8]) -> PathBuf {
    root.join(String::from_utf8_lossy(rel).as_ref())
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct ByteSet {
    bits: [u64; 4],
}

impl ByteSet {
    fn empty() -> Self {
        Self { bits: [0; 4] }
    }

    fn full() -> Self {
        Self {
            bits: [u64::MAX; 4],
        }
    }

    fn add(&mut self, b: u8) {
        self.bits[(b >> 6) as usize] |= 1u64 << (b & 63);
    }

    fn contains(&self, b: u8) -> bool {
        (self.bits[(b >> 6) as usize] >> (b & 63)) & 1 != 0
    }

    fn union(&mut self, other: &ByteSet) {
        for i in 0..4 {
            self.bits[i] |= other.bits[i];
        }
    }

    fn complement(&self) -> Self {
        let mut out = *self;
        for b in &mut out.bits {
            *b = !*b;
        }
        out
    }

    fn count(&self) -> u32 {
        self.bits.iter().map(|x| x.count_ones()).sum()
    }

    fn expand_ascii_ci(&mut self) {
        let original = *self;
        for b in b'A'..=b'Z' {
            if original.contains(b) {
                self.add(b + 32);
            }
        }
        for b in b'a'..=b'z' {
            if original.contains(b) {
                self.add(b - 32);
            }
        }
    }

    fn of_byte(b: u8) -> Self {
        let mut out = Self::empty();
        out.add(b);
        out
    }

    fn of_range(lo: u8, hi: u8) -> Self {
        let mut out = Self::empty();
        if lo <= hi {
            for b in lo..=hi {
                out.add(b);
            }
        }
        out
    }

    fn digits() -> Self {
        Self::of_range(b'0', b'9')
    }

    fn word() -> Self {
        let mut out = Self::empty();
        for b in b'a'..=b'z' {
            out.add(b);
        }
        for b in b'A'..=b'Z' {
            out.add(b);
        }
        for b in b'0'..=b'9' {
            out.add(b);
        }
        out.add(b'_');
        out
    }

    fn space() -> Self {
        let mut out = Self::empty();
        for b in [0x09u8, 0x0a, 0x0b, 0x0c, 0x0d, 0x20] {
            out.add(b);
        }
        out
    }
}

#[derive(Clone, Debug)]
enum Node {
    Empty,
    Literal(Vec<u8>, bool),
    Class(ByteSet),
    Seq(Vec<Node>),
    Alt(Vec<Node>),
    Repeat(Box<Node>, u32),
}

struct Parser<'a> {
    pat: &'a [u8],
    pos: usize,
    ci: bool,
}

impl<'a> Parser<'a> {
    fn new(pat: &'a [u8], ci: bool) -> Self {
        Self { pat, pos: 0, ci }
    }

    fn peek(&self) -> Option<u8> {
        self.pat.get(self.pos).copied()
    }

    fn peek_at(&self, offset: usize) -> Option<u8> {
        self.pat.get(self.pos + offset).copied()
    }

    fn bump(&mut self) -> Option<u8> {
        let b = self.peek()?;
        self.pos += 1;
        Some(b)
    }

    fn expect(&mut self, want: u8) -> Result<(), ()> {
        if self.bump() == Some(want) {
            Ok(())
        } else {
            Err(())
        }
    }

    fn parse(mut self) -> Result<Node, ()> {
        let node = self.parse_alt()?;
        if self.pos != self.pat.len() {
            return Err(());
        }
        Ok(node)
    }

    fn parse_alt(&mut self) -> Result<Node, ()> {
        let mut branches = vec![self.parse_seq()?];
        while self.peek() == Some(b'|') {
            self.pos += 1;
            branches.push(self.parse_seq()?);
        }
        if branches.len() == 1 {
            Ok(branches.remove(0))
        } else {
            Ok(Node::Alt(branches))
        }
    }

    fn parse_seq(&mut self) -> Result<Node, ()> {
        let mut items: Vec<Node> = Vec::new();
        loop {
            match self.peek() {
                None | Some(b')') | Some(b'|') => break,
                Some(b'*') | Some(b'+') | Some(b'?') => return Err(()),
                _ => {}
            }
            let atom = match self.parse_atom()? {
                Some(node) => node,
                None => continue,
            };
            let node = self.parse_quantifier(atom)?;
            push_node(&mut items, node);
        }
        if items.is_empty() {
            Ok(Node::Empty)
        } else if items.len() == 1 {
            Ok(items.remove(0))
        } else {
            Ok(Node::Seq(items))
        }
    }

    fn parse_atom(&mut self) -> Result<Option<Node>, ()> {
        let b = self.peek().ok_or(())?;
        match b {
            b'(' => self.parse_group(),
            b'[' => Ok(Some(self.parse_class()?)),
            b'.' => {
                self.pos += 1;
                // Lines never contain '\n', so every byte can satisfy '.'.
                Ok(Some(Node::Class(ByteSet::full())))
            }
            b'^' | b'$' => {
                self.pos += 1;
                Ok(Some(Node::Empty))
            }
            b'\\' => Ok(Some(self.parse_escape_outside()?)),
            b')' | b'*' | b'+' | b'?' => Err(()),
            _ => {
                self.pos += 1;
                Ok(Some(Node::Literal(vec![b], self.ci)))
            }
        }
    }

    fn parse_group(&mut self) -> Result<Option<Node>, ()> {
        self.pos += 1; // '('
        if self.peek() == Some(b'?') {
            self.pos += 1;
            match self.peek() {
                Some(b':') => {
                    self.pos += 1;
                    let saved = self.ci;
                    let node = self.parse_alt()?;
                    self.expect(b')')?;
                    self.ci = saved;
                    return Ok(Some(node));
                }
                Some(b'=') | Some(b'!') | Some(b'<') | Some(b'>') | Some(b'#') | Some(b'|')
                | Some(b'(') | Some(b'{') => return Err(()),
                _ => {
                    let mut new_ci = self.ci;
                    let mut neg = false;
                    let mut saw = false;
                    loop {
                        let c = self.peek().ok_or(())?;
                        match c {
                            b'-' => {
                                if neg {
                                    return Err(());
                                }
                                neg = true;
                                self.pos += 1;
                            }
                            b':' | b')' => {
                                if !saw {
                                    return Err(());
                                }
                                let closer = c;
                                self.pos += 1;
                                if closer == b')' {
                                    self.ci = new_ci;
                                    return Ok(None);
                                }
                                let saved = self.ci;
                                self.ci = new_ci;
                                let node = self.parse_alt()?;
                                self.expect(b')')?;
                                self.ci = saved;
                                return Ok(Some(node));
                            }
                            b'i' => {
                                new_ci = !neg;
                                saw = true;
                                self.pos += 1;
                            }
                            b'm' | b's' | b'a' | b'd' | b'u' | b'n' => {
                                saw = true;
                                self.pos += 1;
                            }
                            b'x' => {
                                if !neg {
                                    return Err(());
                                }
                                saw = true;
                                self.pos += 1;
                            }
                            _ => return Err(()),
                        }
                    }
                }
            }
        }
        let saved = self.ci;
        let node = self.parse_alt()?;
        self.expect(b')')?;
        self.ci = saved;
        Ok(Some(node))
    }

    fn parse_quantifier(&mut self, node: Node) -> Result<Node, ()> {
        let min = match self.peek() {
            Some(b'*') => {
                self.pos += 1;
                0u32
            }
            Some(b'+') => {
                self.pos += 1;
                1u32
            }
            Some(b'?') => {
                self.pos += 1;
                0u32
            }
            Some(b'{') => {
                let (min, _max) = self.parse_brace_quantifier()?;
                min
            }
            _ => return Ok(node),
        };
        if matches!(self.peek(), Some(b'?') | Some(b'+')) {
            self.pos += 1;
        }
        Ok(Node::Repeat(Box::new(node), min))
    }

    fn parse_brace_quantifier(&mut self) -> Result<(u32, Option<u32>), ()> {
        self.pos += 1; // '{'
        let start = self.pos;
        while let Some(c) = self.peek() {
            if c.is_ascii_digit() {
                self.pos += 1;
            } else {
                break;
            }
        }
        let min_raw = &self.pat[start..self.pos];
        let min = if min_raw.is_empty() {
            None
        } else {
            Some(parse_u32(min_raw)?)
        };
        match self.peek() {
            Some(b'}') => {
                self.pos += 1;
                let m = min.ok_or(())?;
                Ok((m, Some(m)))
            }
            Some(b',') => {
                self.pos += 1;
                let start2 = self.pos;
                while let Some(c) = self.peek() {
                    if c.is_ascii_digit() {
                        self.pos += 1;
                    } else {
                        break;
                    }
                }
                let max_raw = &self.pat[start2..self.pos];
                if self.peek() != Some(b'}') {
                    return Err(());
                }
                self.pos += 1;
                let max = if max_raw.is_empty() {
                    None
                } else {
                    Some(parse_u32(max_raw)?)
                };
                let min = min.unwrap_or(0);
                if let Some(mx) = max {
                    if mx < min {
                        return Err(());
                    }
                }
                Ok((min, max))
            }
            _ => Err(()),
        }
    }

    fn parse_escape_outside(&mut self) -> Result<Node, ()> {
        self.pos += 1; // '\\'
        let b = self.bump().ok_or(())?;
        let ci = self.ci;
        match b {
            b'd' => Ok(Node::Class(ByteSet::digits())),
            b'D' => Ok(Node::Class(ByteSet::digits().complement())),
            b'w' => Ok(Node::Class(ByteSet::word())),
            b'W' => Ok(Node::Class(ByteSet::word().complement())),
            b's' => Ok(Node::Class(ByteSet::space())),
            b'S' => Ok(Node::Class(ByteSet::space().complement())),
            b'b' | b'B' | b'A' | b'z' | b'Z' | b'G' => Ok(Node::Empty),
            b'n' => Ok(Node::Literal(vec![b'\n'], ci)),
            b'r' => Ok(Node::Literal(vec![b'\r'], ci)),
            b't' => Ok(Node::Literal(vec![b'\t'], ci)),
            b'f' => Ok(Node::Literal(vec![0x0c], ci)),
            b'a' => Ok(Node::Literal(vec![0x07], ci)),
            b'e' => Ok(Node::Literal(vec![0x1b], ci)),
            b'x' => {
                let v = self.parse_hex_escape()?;
                Ok(Node::Literal(vec![v], ci))
            }
            // qr/$pattern/ does not expand \Q/\E from an interpolated pattern
            // variable; the regex engine treats them as ordinary escapes.
            // Refuse instead of guessing their meaning.
            b'Q' | b'E' => Err(()),
            b'0'..=b'9' => Err(()),
            b'g' | b'k' | b'p' | b'P' | b'X' | b'C' | b'R' | b'N' | b'h' | b'H' | b'v' | b'V'
            | b'K' | b'c' | b'o' => Err(()),
            _ if b.is_ascii_alphabetic() => Err(()),
            _ => Ok(Node::Literal(vec![b], ci)),
        }
    }

    fn parse_hex_escape(&mut self) -> Result<u8, ()> {
        if self.peek() == Some(b'{') {
            return Err(());
        }
        let start = self.pos;
        let mut count = 0;
        while count < 2 {
            match self.peek() {
                Some(c) if c.is_ascii_hexdigit() => {
                    self.pos += 1;
                    count += 1;
                }
                _ => break,
            }
        }
        if count == 0 {
            return Err(());
        }
        let raw = std::str::from_utf8(&self.pat[start..self.pos]).map_err(|_| ())?;
        let val = u32::from_str_radix(raw, 16).map_err(|_| ())?;
        if val > 0x7f {
            return Err(());
        }
        Ok(val as u8)
    }

    fn parse_class(&mut self) -> Result<Node, ()> {
        self.pos += 1; // '['
        let negated = if self.peek() == Some(b'^') {
            self.pos += 1;
            true
        } else {
            false
        };
        let mut set = ByteSet::empty();
        let mut items = 0usize;
        loop {
            match self.peek() {
                None => return Err(()),
                Some(b']') => {
                    if items == 0 {
                        return Err(());
                    }
                    self.pos += 1;
                    break;
                }
                Some(b'[') => return Err(()),
                _ => {}
            }
            let (unit_set, single) = self.parse_class_unit()?;
            items += 1;
            if self.peek() == Some(b'-')
                && self.peek_at(1).is_some()
                && self.peek_at(1) != Some(b']')
            {
                self.pos += 1; // '-'
                let (_, end_single) = self.parse_class_unit()?;
                let lo = single.ok_or(())?;
                let hi = end_single.ok_or(())?;
                if lo > hi {
                    return Err(());
                }
                for b in lo..=hi {
                    set.add(b);
                }
            } else {
                set.union(&unit_set);
            }
        }
        if self.ci {
            set.expand_ascii_ci();
        }
        if negated {
            set = set.complement();
        }
        Ok(Node::Class(set))
    }

    fn parse_class_unit(&mut self) -> Result<(ByteSet, Option<u8>), ()> {
        let b = self.bump().ok_or(())?;
        match b {
            b'\\' => self.parse_class_escape(),
            b']' => Err(()),
            _ => Ok((ByteSet::of_byte(b), Some(b))),
        }
    }

    fn parse_class_escape(&mut self) -> Result<(ByteSet, Option<u8>), ()> {
        let b = self.bump().ok_or(())?;
        match b {
            b'd' => Ok((ByteSet::digits(), None)),
            b'D' => Ok((ByteSet::digits().complement(), None)),
            b'w' => Ok((ByteSet::word(), None)),
            b'W' => Ok((ByteSet::word().complement(), None)),
            b's' => Ok((ByteSet::space(), None)),
            b'S' => Ok((ByteSet::space().complement(), None)),
            b'n' => Ok((ByteSet::of_byte(b'\n'), Some(b'\n'))),
            b'r' => Ok((ByteSet::of_byte(b'\r'), Some(b'\r'))),
            b't' => Ok((ByteSet::of_byte(b'\t'), Some(b'\t'))),
            b'f' => Ok((ByteSet::of_byte(0x0c), Some(0x0c))),
            b'a' => Ok((ByteSet::of_byte(0x07), Some(0x07))),
            b'e' => Ok((ByteSet::of_byte(0x1b), Some(0x1b))),
            b'b' => Ok((ByteSet::of_byte(0x08), Some(0x08))),
            b'x' => {
                let v = self.parse_hex_escape()?;
                Ok((ByteSet::of_byte(v), Some(v)))
            }
            b'0'..=b'9' => Err(()),
            b'Q' | b'E' | b'g' | b'k' | b'p' | b'P' | b'X' | b'C' | b'R' | b'N' | b'h' | b'H'
            | b'v' | b'V' | b'K' | b'c' | b'o' => Err(()),
            _ if b.is_ascii_alphabetic() => Err(()),
            _ => Ok((ByteSet::of_byte(b), Some(b))),
        }
    }
}

fn parse_u32(raw: &[u8]) -> Result<u32, ()> {
    let text = std::str::from_utf8(raw).map_err(|_| ())?;
    text.parse::<u32>().map_err(|_| ())
}

fn push_node(items: &mut Vec<Node>, node: Node) {
    match node {
        Node::Empty => {}
        Node::Literal(bytes, ci) if !bytes.is_empty() => {
            if let Some(Node::Literal(prev, prev_ci)) = items.last_mut() {
                if *prev_ci == ci {
                    prev.extend_from_slice(&bytes);
                    return;
                }
            }
            items.push(Node::Literal(bytes, ci));
        }
        Node::Literal(_, _) => {}
        other => items.push(other),
    }
}

#[derive(Clone, Debug)]
enum Cond {
    None,
    Lit { parts: Vec<Vec<u8>>, ci: bool },
    Class(ByteSet),
}

fn node_cond(node: &Node) -> Cond {
    match node {
        Node::Empty => Cond::None,
        Node::Literal(bytes, ci) => {
            if bytes.is_empty() {
                Cond::None
            } else {
                Cond::Lit {
                    parts: vec![bytes.clone()],
                    ci: *ci,
                }
            }
        }
        Node::Class(set) => Cond::Class(*set),
        Node::Repeat(child, min) => {
            if *min == 0 {
                Cond::None
            } else {
                node_cond(child)
            }
        }
        Node::Seq(items) => {
            let mut best = Cond::None;
            let mut best_score = 0u32;
            for item in items {
                let c = node_cond(item);
                let score = cond_score(&c);
                if score > best_score {
                    best = c;
                    best_score = score;
                }
            }
            best
        }
        Node::Alt(branches) => {
            let mut merged: Option<Cond> = None;
            for branch in branches {
                let c = node_cond(branch);
                if matches!(c, Cond::None) {
                    return Cond::None;
                }
                merged = Some(match merged {
                    None => c,
                    Some(prev) => or_cond(prev, c),
                });
            }
            merged.unwrap_or(Cond::None)
        }
    }
}

fn cond_score(c: &Cond) -> u32 {
    match c {
        Cond::None => 0,
        Cond::Lit { parts, .. } => {
            let min_len = parts.iter().map(|p| p.len()).min().unwrap_or(0);
            if min_len == 0 {
                0
            } else {
                100_000u32.saturating_add((min_len.min(1000) as u32) * 1000)
            }
        }
        Cond::Class(set) => 10_000u32.saturating_sub(set.count()),
    }
}

fn or_cond(a: Cond, b: Cond) -> Cond {
    match (a, b) {
        (Cond::None, _) | (_, Cond::None) => Cond::None,
        (
            Cond::Lit {
                parts: mut pa,
                ci: ca,
            },
            Cond::Lit { parts: pb, ci: cb },
        ) => {
            if ca == cb {
                pa.extend(pb);
                dedup_parts(&mut pa);
                Cond::Lit { parts: pa, ci: ca }
            } else {
                let mut set = ByteSet::empty();
                add_literal_bytes(&mut set, &pa, ca);
                add_literal_bytes(&mut set, &pb, cb);
                Cond::Class(set)
            }
        }
        (Cond::Lit { parts, ci }, Cond::Class(mut set))
        | (Cond::Class(mut set), Cond::Lit { parts, ci }) => {
            add_literal_bytes(&mut set, &parts, ci);
            Cond::Class(set)
        }
        (Cond::Class(mut a), Cond::Class(b)) => {
            a.union(&b);
            Cond::Class(a)
        }
    }
}

fn dedup_parts(parts: &mut Vec<Vec<u8>>) {
    let mut kept: Vec<Vec<u8>> = Vec::with_capacity(parts.len());
    for part in parts.drain(..) {
        if !kept.iter().any(|p| p == &part) {
            kept.push(part);
        }
    }
    *parts = kept;
}

fn add_literal_bytes(set: &mut ByteSet, parts: &[Vec<u8>], ci: bool) {
    for part in parts {
        for &b in part {
            set.add(b);
            if ci && b.is_ascii_alphabetic() {
                set.add(b ^ 32);
            }
        }
    }
}

enum MatcherKind {
    Lit {
        parts: Vec<Vec<u8>>,
        finders: Vec<Finder<'static>>,
        ci: bool,
    },
    Class(ByteSet),
}

struct Matcher {
    kind: MatcherKind,
    passthrough_non_ascii: bool,
}

impl Matcher {
    fn from_cond(cond: Cond) -> Self {
        match cond {
            Cond::Lit { parts, ci } => {
                let finders = if ci {
                    Vec::new()
                } else {
                    parts.iter().map(|p| Finder::new(p).into_owned()).collect()
                };
                Self {
                    kind: MatcherKind::Lit { parts, finders, ci },
                    passthrough_non_ascii: ci,
                }
            }
            Cond::Class(set) => Self {
                kind: MatcherKind::Class(set),
                passthrough_non_ascii: true,
            },
            Cond::None => unreachable!(),
        }
    }

    fn needs_passthrough(&self) -> bool {
        self.passthrough_non_ascii
    }

    fn is_candidate(&self, line: &[u8], file_ascii: bool) -> bool {
        if self.passthrough_non_ascii && !file_ascii && line.iter().any(|&b| b >= 0x80) {
            return true;
        }
        match &self.kind {
            MatcherKind::Lit { parts, finders, ci } => {
                if *ci {
                    parts.iter().any(|p| find_ascii_ci(line, p))
                } else {
                    finders.iter().any(|f| f.find(line).is_some())
                }
            }
            MatcherKind::Class(set) => line.iter().any(|&b| set.contains(b)),
        }
    }
}

fn find_ascii_ci(haystack: &[u8], needle: &[u8]) -> bool {
    if needle.is_empty() {
        return true;
    }
    let first = needle[0];
    let mut pos = 0usize;
    while pos < haystack.len() {
        let idx = if first.is_ascii_alphabetic() {
            memchr::memchr2(
                first.to_ascii_lowercase(),
                first.to_ascii_uppercase(),
                &haystack[pos..],
            )
        } else {
            memchr::memchr(first, &haystack[pos..])
        };
        let idx = match idx {
            Some(i) => i,
            None => return false,
        };
        let start = pos + idx;
        if start + needle.len() <= haystack.len()
            && haystack[start..start + needle.len()].eq_ignore_ascii_case(needle)
        {
            return true;
        }
        pos = start + 1;
    }
    false
}

struct Args {
    root: PathBuf,
    target: OsString,
    pattern: Vec<u8>,
    include: Option<Vec<u8>>,
    ignore_case: bool,
}

fn usage() {
    eprintln!(
        "usage: jawnos-grep --root DIR --target PATH --pattern REGEX [--include GLOB] [--ignore-case]"
    );
}

fn parse_args() -> Result<Args, i32> {
    let mut args = env::args_os().skip(1);
    let mut root: Option<PathBuf> = None;
    let mut target: Option<OsString> = None;
    let mut pattern: Option<Vec<u8>> = None;
    let mut include: Option<Vec<u8>> = None;
    let mut ignore_case = false;
    while let Some(arg) = args.next() {
        let text = arg.to_string_lossy();
        match text.as_ref() {
            "--root" => {
                root = args.next().map(PathBuf::from);
            }
            "--target" => {
                target = args.next();
            }
            "--pattern" => {
                pattern = args.next().map(|v| os_bytes(v.as_os_str()));
            }
            "--include" => {
                include = args.next().map(|v| os_bytes(v.as_os_str()));
            }
            "--ignore-case" => ignore_case = true,
            "--help" | "-h" => {
                usage();
                return Err(0);
            }
            other => {
                eprintln!("jawnos-grep: unknown argument: {other}");
                usage();
                return Err(EXIT_USAGE);
            }
        }
    }
    let root = match root {
        Some(v) => v,
        None => {
            eprintln!("jawnos-grep: --root is required");
            usage();
            return Err(EXIT_USAGE);
        }
    };
    let target = match target {
        Some(v) => v,
        None => {
            eprintln!("jawnos-grep: --target is required");
            usage();
            return Err(EXIT_USAGE);
        }
    };
    let pattern = match pattern {
        Some(v) => v,
        None => {
            eprintln!("jawnos-grep: --pattern is required");
            usage();
            return Err(EXIT_USAGE);
        }
    };
    Ok(Args {
        root,
        target,
        pattern,
        include,
        ignore_case,
    })
}

fn glob_match(text: &[u8], pattern: &[u8], path_mode: bool) -> bool {
    let n = text.len();
    let m = pattern.len();
    let mut memo = vec![-1i8; (n + 1) * (m + 1)];

    fn rec(
        text: &[u8],
        pattern: &[u8],
        ti: usize,
        pi: usize,
        path_mode: bool,
        memo: &mut [i8],
    ) -> bool {
        let idx = ti * (pattern.len() + 1) + pi;
        if memo[idx] >= 0 {
            return memo[idx] == 1;
        }
        let res = if pi == pattern.len() {
            ti == text.len()
        } else {
            match pattern[pi] {
                b'*' if pi + 1 < pattern.len() && pattern[pi + 1] == b'*' => {
                    let next = pi + 2;
                    let slash = path_mode && next < pattern.len() && pattern[next] == b'/';
                    let zero = if slash {
                        rec(text, pattern, ti, next + 1, path_mode, memo)
                    } else {
                        rec(text, pattern, ti, next, path_mode, memo)
                    };
                    zero || (ti < text.len() && rec(text, pattern, ti + 1, pi, path_mode, memo))
                }
                b'*' => {
                    let zero = rec(text, pattern, ti, pi + 1, path_mode, memo);
                    zero || (ti < text.len()
                        && (!path_mode || text[ti] != b'/')
                        && rec(text, pattern, ti + 1, pi, path_mode, memo))
                }
                b'?' => {
                    ti < text.len()
                        && (!path_mode || text[ti] != b'/')
                        && rec(text, pattern, ti + 1, pi + 1, path_mode, memo)
                }
                c => {
                    ti < text.len()
                        && text[ti] == c
                        && rec(text, pattern, ti + 1, pi + 1, path_mode, memo)
                }
            }
        };
        memo[idx] = if res { 1 } else { 0 };
        res
    }

    rec(text, pattern, 0, 0, path_mode, &mut memo)
}

fn include_match(path: &[u8], include: &[u8]) -> bool {
    if include.is_empty() || include.len() > 512 {
        return true;
    }
    let slash = include.contains(&b'/');
    if slash {
        let mut pat = include;
        while let Some(rest) = pat.strip_prefix(b"./") {
            pat = rest;
        }
        glob_match(path, pat, true)
    } else {
        let base = match path.iter().rposition(|&b| b == b'/') {
            Some(pos) => &path[pos + 1..],
            None => path,
        };
        glob_match(base, include, false)
    }
}

fn parse_condition(pattern: &[u8], ignore_case: bool) -> Result<Cond, ()> {
    if pattern.is_empty() || pattern.len() > 500 || !pattern.iter().all(|&b| b < 0x80) {
        return Err(());
    }
    let ast = Parser::new(pattern, ignore_case).parse()?;
    let cond = node_cond(&ast);
    if matches!(cond, Cond::None) {
        return Err(());
    }
    Ok(cond)
}

fn git_files(root: &Path, target: &OsStr) -> Result<Vec<Vec<u8>>, String> {
    let output = Command::new("git")
        .arg("--literal-pathspecs")
        .arg("-C")
        .arg(root)
        .arg("ls-files")
        .arg("-z")
        .arg("--cached")
        .arg("--others")
        .arg("--exclude-standard")
        .arg("--")
        .arg(target)
        .output()
        .map_err(|e| format!("git ls-files: {e}"))?;
    if !output.status.success() {
        let err = String::from_utf8_lossy(&output.stderr);
        return Err(format!("git ls-files failed: {}", err.trim()));
    }
    let mut files = Vec::new();
    for part in output.stdout.split(|&b| b == 0) {
        if !part.is_empty() {
            files.push(part.to_vec());
        }
    }
    Ok(files)
}

fn emit_line(out: &mut Vec<u8>, rel: &[u8], lineno: u64, line: &[u8]) {
    out.extend_from_slice(rel);
    out.push(0);
    out.extend_from_slice(lineno.to_string().as_bytes());
    out.push(0);
    out.extend_from_slice(line);
    out.push(b'\n');
}

// Large files are scanned in bounded chunks so a huge tracked text file cannot
// make the helper allocate its whole size. A NUL anywhere discards the file,
// matching the small-file binary skip.
fn scan_stream(file: &mut File, rel: &[u8], matcher: &Matcher) -> Option<Vec<u8>> {
    let mut out = Vec::new();
    let mut pending: Vec<u8> = Vec::new();
    let mut chunk = [0u8; 65536];
    let mut lineno = 1u64;
    loop {
        let n = match file.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => n,
            Err(_) => return None,
        };
        if memchr::memchr(0, &chunk[..n]).is_some() {
            return None;
        }
        pending.extend_from_slice(&chunk[..n]);
        let mut start = 0usize;
        while let Some(idx) = memchr::memchr(b'\n', &pending[start..]) {
            let end = start + idx;
            let line = &pending[start..end];
            if matcher.is_candidate(line, false) {
                emit_line(&mut out, rel, lineno, line);
            }
            lineno += 1;
            start = end + 1;
        }
        if start > 0 {
            pending.drain(..start);
        }
    }
    if !pending.is_empty() && matcher.is_candidate(&pending, false) {
        emit_line(&mut out, rel, lineno, &pending);
    }
    Some(out)
}

fn scan_file(path: &Path, rel: &[u8], matcher: &Matcher) -> Vec<u8> {
    let meta = match std::fs::symlink_metadata(path) {
        Ok(m) => m,
        Err(_) => return Vec::new(),
    };
    if meta.file_type().is_symlink() || !meta.file_type().is_file() {
        return Vec::new();
    }
    let mut file = match File::open(path) {
        Ok(f) => f,
        Err(_) => return Vec::new(),
    };
    if meta.len() > 8 * 1024 * 1024 {
        return match scan_stream(&mut file, rel, matcher) {
            Some(out) => out,
            None => Vec::new(),
        };
    }
    let mut head = [0u8; 8192];
    let n = match file.read(&mut head) {
        Ok(n) => n,
        Err(_) => return Vec::new(),
    };
    if n == 0 || memchr::memchr(0, &head[..n]).is_some() {
        return Vec::new();
    }
    let mut big: Vec<u8> = Vec::new();
    let buf: &[u8] = if n < head.len() || meta.len() <= n as u64 {
        &head[..n]
    } else {
        big.extend_from_slice(&head[..n]);
        let remaining = meta.len().saturating_sub(n as u64);
        if remaining <= 64 * 1024 * 1024 {
            big.reserve(remaining as usize);
        }
        if file.read_to_end(&mut big).is_err() {
            return Vec::new();
        }
        if memchr::memchr(0, &big[n..]).is_some() {
            return Vec::new();
        }
        &big
    };
    let file_ascii = if matcher.needs_passthrough() {
        !buf.iter().any(|&b| b >= 0x80)
    } else {
        true
    };
    // Most files do not contain the required condition at all. Check the whole
    // buffer first so a rare pattern avoids a per-line scan and newline walk.
    // A non-ASCII file under a case-insensitive/class condition must be walked
    // because its non-ASCII lines are always candidates.
    let must_walk = matcher.needs_passthrough() && !file_ascii;
    if !must_walk && !matcher.is_candidate(buf, true) {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut start = 0usize;
    let mut lineno = 1u64;
    let len = buf.len();
    while start < len {
        let (line_end, next) = match memchr::memchr(b'\n', &buf[start..]) {
            Some(idx) => {
                let end = start + idx;
                (end, end + 1)
            }
            None => (len, len),
        };
        let line = &buf[start..line_end];
        if matcher.is_candidate(line, file_ascii) {
            emit_line(&mut out, rel, lineno, line);
        }
        lineno += 1;
        start = next;
    }
    out
}

fn run() -> i32 {
    let args = match parse_args() {
        Ok(a) => a,
        Err(code) => return code,
    };
    let cond = match parse_condition(&args.pattern, args.ignore_case) {
        Ok(c) => c,
        Err(()) => {
            eprintln!("jawnos-grep: pattern needs the exact Perl scanner");
            return EXIT_UNSUPPORTED;
        }
    };
    let matcher = Matcher::from_cond(cond);
    let mut files = match git_files(&args.root, args.target.as_os_str()) {
        Ok(f) => f,
        Err(e) => {
            eprintln!("jawnos-grep: {e}");
            return EXIT_SEARCH;
        }
    };
    if let Some(include) = &args.include {
        files.retain(|rel| include_match(rel, include));
    }
    let stdout = io::stdout();
    let mut out = io::BufWriter::with_capacity(64 * 1024, stdout.lock());
    for chunk in files.chunks(BATCH_FILES) {
        let results: Vec<Vec<u8>> = chunk
            .par_iter()
            .map(|rel| {
                let path = path_from_root(&args.root, rel);
                scan_file(&path, rel, &matcher)
            })
            .collect();
        let mut wrote = false;
        for buf in results {
            if buf.is_empty() {
                continue;
            }
            if out.write_all(&buf).is_err() {
                return 0;
            }
            wrote = true;
        }
        if wrote && out.flush().is_err() {
            return 0;
        }
    }
    0
}

fn main() {
    std::process::exit(run());
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cond(pattern: &str, ci: bool) -> Cond {
        parse_condition(pattern.as_bytes(), ci).expect("supported pattern")
    }

    fn lit_parts(c: &Cond) -> Vec<String> {
        match c {
            Cond::Lit { parts, .. } => parts
                .iter()
                .map(|p| String::from_utf8_lossy(p).into_owned())
                .collect(),
            other => panic!("not a literal condition: {other:?}"),
        }
    }

    #[test]
    fn alternation_extracts_literal_alternatives() {
        let c = cond(r"\b(table|laptop)\b", false);
        let mut parts = lit_parts(&c);
        parts.sort();
        assert_eq!(parts, vec!["laptop", "table"]);
        match c {
            Cond::Lit { ci, .. } => assert!(!ci),
            _ => unreachable!(),
        }
    }

    #[test]
    fn concatenation_merges_literals_and_keeps_required_piece() {
        assert_eq!(lit_parts(&cond("sub thing", false)), vec!["sub thing"]);
        assert_eq!(lit_parts(&cond(r"foo\bbar", false)), vec!["foobar"]);
    }

    #[test]
    fn optional_pieces_are_not_required() {
        let c = cond(r"(?:foo)?bar", false);
        assert_eq!(lit_parts(&c), vec!["bar"]);
        assert!(parse_condition(b"a*", false).is_err());
        assert!(parse_condition(b"^$", false).is_err());
    }

    #[test]
    fn class_and_escaped_classes_produce_byte_sets() {
        for pattern in ["[0-9]+", r"\d+", "[[:digit:]]"] {
            let parsed = parse_condition(pattern.as_bytes(), false);
            if pattern.contains("[:") {
                assert!(parsed.is_err(), "POSIX class must fall back");
            } else {
                match parsed.expect("class supported") {
                    Cond::Class(set) => assert_eq!(set.count(), 10),
                    other => panic!("not a class: {other:?}"),
                }
            }
        }
        match cond(r"[a-z]+", true) {
            Cond::Class(set) => assert_eq!(set.count(), 52),
            other => panic!("not a class: {other:?}"),
        }
    }

    #[test]
    fn unsupported_constructs_refuse_instead_of_guessing() {
        for pattern in [
            r"(?=foo)bar",
            r"(?<=foo)bar",
            r"(a)\1",
            r"\x{263A}",
            r"\x80",
            r"\p{L}",
            r"(?x)foo bar",
            "caf\u{00e9}",
        ] {
            assert!(
                parse_condition(pattern.as_bytes(), false).is_err(),
                "expected fallback for {pattern}"
            );
        }
    }

    #[test]
    fn include_globs_match_perl_path_semantics() {
        assert!(include_match(b"lib/Thing.pm", b"*.pm"));
        assert!(include_match(b"lib/Thing.pm", b"T*.pm"));
        assert!(!include_match(b"lib/Thing.pm", b"*.js"));
        assert!(include_match(b"lib/Thing.pm", b"lib/*.pm"));
        assert!(!include_match(b"lib/sub/Thing.pm", b"lib/*.pm"));
        assert!(include_match(b"lib/sub/Thing.pm", b"lib/**/*.pm"));
        assert!(include_match(b"lib/Thing.pm", b"lib/**/*.pm"));
        assert!(include_match(b"a/b/c.txt", b"./a/**/c.txt"));
        assert!(include_match(b"anything", b""));
    }

    #[test]
    fn case_insensitive_non_ascii_line_is_always_a_candidate() {
        let m = Matcher::from_cond(cond("k", true));
        let kelvin = "\u{212a}".as_bytes();
        assert!(m.is_candidate(kelvin, false));
        assert!(m.is_candidate(b"K", true));
        assert!(!m.is_candidate(b"z", true));
        let exact = Matcher::from_cond(cond("k", false));
        assert!(!exact.is_candidate(kelvin, false));
        assert!(exact.is_candidate(b"k", true));
    }
}
