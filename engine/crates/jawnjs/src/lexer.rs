//! A small dependency-free JavaScript lexer for `jawnjs` (A4.6).
//!
//! Produces one token per lexeme with line tracking; the parser owns error
//! recovery and resource bounds. Comments and whitespace are skipped.

use crate::JsError;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Kw {
    Var,
    Let,
    Const,
    Function,
    Return,
    If,
    Else,
    While,
    For,
    Switch,
    Case,
    Do,
    Default,
    Break,
    Continue,
    Throw,
    Try,
    Catch,
    Finally,
    New,
    Class,
    Extends,
    Super,
    Typeof,
    Void,
    Delete,
    In,
    Instanceof,
    This,
    True,
    False,
    Null,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Tok {
    Num(f64),
    Str(String),
    /// A template literal: literal chunks and the raw source of each `${}`
    /// interpolation (the parser parses each interpolation as an expression).
    Template(Vec<TemplatePart>),
    /// A regex literal: pattern source and flags (`/pat/flags`).
    Regex { pattern: String, flags: String },
    /// A BigInt literal (`10n`), stored as its decimal digit string.
    BigInt(String),
    Ident(String),
    Kw(Kw),
    Punct(String),
    Eof,
}

/// One piece of a template literal token.
#[derive(Debug, Clone, PartialEq)]
pub enum TemplatePart {
    Literal(String),
    Expr(String),
}

/// 1-based source position of one token (A4.10.0).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TokenSpan {
    pub line: usize,
    pub column: usize,
}

pub struct Lexer<'a> {
    src: &'a [u8],
    pos: usize,
    line: usize,
    column: usize,
}

fn keyword(word: &str) -> Option<Kw> {
    Some(match word {
        "var" => Kw::Var,
        "let" => Kw::Let,
        "const" => Kw::Const,
        "function" => Kw::Function,
        "return" => Kw::Return,
        "if" => Kw::If,
        "else" => Kw::Else,
        "while" => Kw::While,
        "for" => Kw::For,
        "switch" => Kw::Switch,
        "case" => Kw::Case,
        "do" => Kw::Do,
        "default" => Kw::Default,
        "break" => Kw::Break,
        "continue" => Kw::Continue,
        "throw" => Kw::Throw,
        "try" => Kw::Try,
        "catch" => Kw::Catch,
        "finally" => Kw::Finally,
        "new" => Kw::New,
        "class" => Kw::Class,
        "extends" => Kw::Extends,
        "super" => Kw::Super,
        "typeof" => Kw::Typeof,
        "void" => Kw::Void,
        "delete" => Kw::Delete,
        "in" => Kw::In,
        "instanceof" => Kw::Instanceof,
        "this" => Kw::This,
        "true" => Kw::True,
        "false" => Kw::False,
        "null" => Kw::Null,
        _ => return None,
    })
}

impl<'a> Lexer<'a> {
    pub fn new(src: &'a str) -> Lexer<'a> {
        Lexer {
            src: src.as_bytes(),
            pos: 0,
            line: 1,
            column: 1,
        }
    }

    fn peek(&self, at: usize) -> Option<u8> {
        self.src.get(self.pos + at).copied()
    }

    fn bump(&mut self) -> Option<u8> {
        let ch = self.src.get(self.pos).copied()?;
        self.pos += 1;
        if ch == b'\n' {
            self.line += 1;
            self.column = 1;
        } else {
            self.column += 1;
        }
        Some(ch)
    }

    fn err_msg(&self, message: impl Into<String>) -> JsError {
        let message = message.into();
        let mut error = JsError::new(format!(
            "lex error on line {}, column {}: {message}",
            self.line, self.column
        ))
        .with_location(self.line, self.column);
        if self.pos >= self.src.len() {
            error = error.with_incomplete();
        }
        error
    }

    fn err<T>(&self, message: impl Into<String>) -> Result<T, JsError> {
        Err(self.err_msg(message))
    }

    fn skip_ws_and_comments(&mut self) -> Result<(), JsError> {
        loop {
            while let Some(ch) = self.peek(0) {
                if ch.is_ascii_whitespace() {
                    self.bump();
                } else {
                    break;
                }
            }
            match (self.peek(0), self.peek(1)) {
                (Some(b'/'), Some(b'/')) => {
                    while let Some(ch) = self.bump() {
                        if ch == b'\n' {
                            break;
                        }
                    }
                }
                (Some(b'/'), Some(b'*')) => {
                    self.bump();
                    self.bump();
                    let mut closed = false;
                    while let Some(ch) = self.bump() {
                        if ch == b'*' && self.peek(0) == Some(b'/') {
                            self.bump();
                            closed = true;
                            break;
                        }
                    }
                    if !closed {
                        return self.err("unterminated block comment");
                    }
                }
                _ => break,
            }
        }
        Ok(())
    }

    fn read_string(&mut self, quote: u8) -> Result<String, JsError> {
        self.bump(); // opening quote
        let mut out = String::new();
        loop {
            let Some(ch) = self.bump() else {
                return self.err("unterminated string");
            };
            if ch == quote {
                break;
            }
            if ch == b'\\' {
                let Some(esc) = self.bump() else {
                    return self.err("bad string escape");
                };
                match esc {
                    b'n' => out.push('\n'),
                    b't' => out.push('\t'),
                    b'r' => out.push('\r'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000C}'),
                    b'v' => out.push('\u{000B}'),
                    b'0' => out.push('\0'),
                    b'\\' => out.push('\\'),
                    b'\'' => out.push('\''),
                    b'"' => out.push('"'),
                    b'`' => out.push('`'),
                    b'/' => out.push('/'),
                    b'u' => {
                        let mut code: u32 = 0;
                        for _ in 0..4 {
                            let Some(d) = self.bump() else {
                                return self.err("bad \\u escape");
                            };
                            let hex = (d as char).to_digit(16).ok_or_else(|| {
                                self.err_msg("bad \\u hex")
                            })?;
                            code = code * 16 + hex;
                        }
                        if let Some(c) = char::from_u32(code) {
                            out.push(c);
                        } else {
                            return self.err("invalid unicode escape");
                        }
                    }
                    b'x' => {
                        let mut code: u32 = 0;
                        for _ in 0..2 {
                            let Some(d) = self.bump() else {
                                return self.err("bad \\x escape");
                            };
                            let hex = (d as char).to_digit(16).ok_or_else(|| {
                                self.err_msg("bad \\x hex")
                            })?;
                            code = code * 16 + hex;
                        }
                        out.push(code as u8 as char);
                    }
                    other => {
                        // Unknown escape: keep the literal character.
                        out.push(other as char);
                    }
                }
            } else {
                // Input is UTF-8; bytes above 0x7f are part of a character.
                if ch < 0x80 {
                    out.push(ch as char);
                } else {
                    // Reconstruct the full UTF-8 sequence.
                    let mut bytes = vec![ch];
                    while let Some(next) = self.peek(0) {
                        if next >= 0x80 && next < 0xC0 && bytes.len() < 4 {
                            bytes.push(self.bump().unwrap());
                        } else {
                            break;
                        }
                    }
                    match std::str::from_utf8(&bytes) {
                        Ok(s) => out.push_str(s),
                        Err(_) => return self.err("invalid utf-8 in string"),
                    }
                }
            }
        }
        Ok(out)
    }

    /// Decode one escape sequence; the leading backslash has already been
    /// consumed. `read_string` and `read_template` share it.
    fn read_escape(&mut self, out: &mut String) -> Result<(), JsError> {
        let Some(esc) = self.bump() else {
            return self.err("bad string escape");
        };
        match esc {
            b'n' => out.push('\n'),
            b't' => out.push('\t'),
            b'r' => out.push('\r'),
            b'b' => out.push('\u{0008}'),
            b'f' => out.push('\u{000C}'),
            b'v' => out.push('\u{000B}'),
            b'0' => out.push('\0'),
            b'\\' => out.push('\\'),
            b'\'' => out.push('\''),
            b'"' => out.push('"'),
            b'`' => out.push('`'),
            b'$' => out.push('$'),
            b'/' => out.push('/'),
            b'u' => {
                let mut code: u32 = 0;
                for _ in 0..4 {
                    let Some(d) = self.bump() else {
                        return self.err("bad \\u escape");
                    };
                    let hex = (d as char).to_digit(16).ok_or_else(|| {
                        self.err_msg("bad \\u hex")
                    })?;
                    code = code * 16 + hex;
                }
                if let Some(c) = char::from_u32(code) {
                    out.push(c);
                } else {
                    return self.err("invalid unicode escape");
                }
            }
            b'x' => {
                let mut code: u32 = 0;
                for _ in 0..2 {
                    let Some(d) = self.bump() else {
                        return self.err("bad \\x escape");
                    };
                    let hex = (d as char).to_digit(16).ok_or_else(|| {
                        self.err_msg("bad \\x hex")
                    })?;
                    code = code * 16 + hex;
                }
                out.push(code as u8 as char);
            }
            other => {
                // Unknown escape: keep the literal character.
                out.push(other as char);
            }
        }
        Ok(())
    }

    /// Scan a template literal (the opening backtick is current) into literal
    /// chunks and raw `${...}` expression sources. Interpolations may nest
    /// braces and contain strings, templates and comments; the matching `}`
    /// closes the interpolation.
    fn read_template(&mut self) -> Result<Vec<TemplatePart>, JsError> {
        self.bump(); // opening backtick
        let mut parts: Vec<TemplatePart> = Vec::new();
        let mut literal = String::new();
        loop {
            let Some(ch) = self.bump() else {
                return self.err("unterminated template literal");
            };
            match ch {
                b'`' => {
                    parts.push(TemplatePart::Literal(literal));
                    return Ok(parts);
                }
                b'\\' => self.read_escape(&mut literal)?,
                b'$' if self.peek(0) == Some(b'{') => {
                    self.bump(); // consume {
                    parts.push(TemplatePart::Literal(std::mem::take(&mut literal)));
                    let expr = self.read_template_expr()?;
                    parts.push(TemplatePart::Expr(expr));
                }
                b'\r' => {
                    // Normalize CRLF/CR to LF like the source text.
                    if self.peek(0) == Some(b'\n') {
                        self.bump();
                    }
                    literal.push('\n');
                }
                other => {
                    if other < 0x80 {
                        literal.push(other as char);
                    } else {
                        let mut bytes = vec![other];
                        while let Some(next) = self.peek(0) {
                            if next >= 0x80 && next < 0xC0 && bytes.len() < 4 {
                                bytes.push(self.bump().unwrap());
                            } else {
                                break;
                            }
                        }
                        match std::str::from_utf8(&bytes) {
                            Ok(s) => literal.push_str(s),
                            Err(_) => return self.err("invalid utf-8 in template"),
                        }
                    }
                }
            }
        }
    }

    /// Capture the raw source of one `${ ... }` interpolation with brace
    /// matching, skipping strings, nested templates and comments.
    fn read_template_expr(&mut self) -> Result<String, JsError> {
        let mut out = String::new();
        let mut depth = 1usize;
        loop {
            let Some(ch) = self.peek(0) else {
                return self.err("unterminated template interpolation");
            };
            match ch {
                b'}' => {
                    self.bump();
                    depth -= 1;
                    if depth == 0 {
                        return Ok(out);
                    }
                    out.push('}');
                }
                b'{' => {
                    self.bump();
                    depth += 1;
                    out.push('{');
                }
                b'\'' | b'"' => {
                    let quote = ch;
                    self.bump();
                    out.push(quote as char);
                    loop {
                        let Some(c) = self.bump() else {
                            return self.err("unterminated string in template interpolation");
                        };
                        out.push(c as char);
                        if c == b'\\' {
                            if let Some(esc) = self.bump() {
                                out.push(esc as char);
                            }
                        } else if c == quote {
                            break;
                        }
                    }
                }
                b'`' => {
                    // Nested template: re-scan through the same routine and
                    // splice its raw source back so the sub-parser sees it.
                    self.bump();
                    out.push('`');
                    let start = self.pos;
                    // Walk the nested template to its closing backtick with
                    // the same brace/string rules.
                    let mut nested_depth = 0usize;
                    loop {
                        let Some(c) = self.bump() else {
                            return self.err("unterminated nested template");
                        };
                        match c {
                            b'\\' => {
                                self.bump();
                            }
                            b'`' if nested_depth == 0 => break,
                            b'$' if self.peek(0) == Some(b'{') => {
                                self.bump();
                                nested_depth += 1;
                            }
                            b'}' if nested_depth > 0 => nested_depth -= 1,
                            _ => {}
                        }
                    }
                    out.push_str(&String::from_utf8_lossy(&self.src[start..self.pos]));
                }
                b'/' if self.peek(1) == Some(b'/') => {
                    while let Some(c) = self.bump() {
                        out.push(c as char);
                        if c == b'\n' {
                            break;
                        }
                    }
                }
                b'/' if self.peek(1) == Some(b'*') => {
                    self.bump();
                    self.bump();
                    out.push_str("/*");
                    let mut closed = false;
                    while let Some(c) = self.bump() {
                        out.push(c as char);
                        if c == b'*' && self.peek(0) == Some(b'/') {
                            out.push('/');
                            self.bump();
                            closed = true;
                            break;
                        }
                    }
                    if !closed {
                        return self.err("unterminated comment in template interpolation");
                    }
                }
                other => {
                    self.bump();
                    if other < 0x80 {
                        out.push(other as char);
                    } else {
                        let mut bytes = vec![other];
                        while let Some(next) = self.peek(0) {
                            if next >= 0x80 && next < 0xC0 && bytes.len() < 4 {
                                bytes.push(self.bump().unwrap());
                            } else {
                                break;
                            }
                        }
                        match std::str::from_utf8(&bytes) {
                            Ok(s) => out.push_str(s),
                            Err(_) => return self.err("invalid utf-8 in template"),
                        }
                    }
                }
            }
        }
    }

    /// A `/` starts a regex literal unless the previous token can end an
    /// expression (then it is division). A `)` closing an `if`/`while`/`for`/`with`
    /// head is followed by a statement, so a regex literal may start it:
    /// `for (...; p++) /^\s*--/.test(x) || ...` (job 00000271).
    fn regex_allowed(tokens: &[(Tok, TokenSpan)]) -> bool {
        let Some(prev) = tokens.last().map(|(tok, _)| tok) else {
            return true;
        };
        match prev {
            Tok::Ident(_)
            | Tok::Num(_)
            | Tok::BigInt(_)
            | Tok::Str(_)
            | Tok::Template(_)
            | Tok::Regex { .. }
            | Tok::Eof => false,
            Tok::Kw(kw) => !matches!(kw, Kw::This | Kw::True | Kw::False | Kw::Null),
            Tok::Punct(p) => match p.as_str() {
                ")" => {
                    let mut depth = 0usize;
                    let mut open = None;
                    for i in (0..tokens.len()).rev() {
                        if let Tok::Punct(q) = &tokens[i].0 {
                            if q == ")" {
                                depth += 1;
                            } else if q == "(" {
                                depth = depth.saturating_sub(1);
                                if depth == 0 {
                                    open = Some(i);
                                    break;
                                }
                            }
                        }
                    }
                    match open {
                        Some(i) if i > 0 => {
                            let mut before = i - 1;
                            if matches!(&tokens[before].0, Tok::Ident(name) if name == "await") {
                                before = before.saturating_sub(1);
                            }
                            matches!(
                                tokens.get(before).map(|(tok, _)| tok),
                                Some(Tok::Kw(Kw::If | Kw::While | Kw::For))
                            )
                        }
                        _ => false,
                    }
                }
                "]" | "++" | "--" => false,
                _ => true,
            },
        }
    }

    /// Scan `/pattern/flags` starting at the opening slash.
    fn read_regex(&mut self) -> Result<Tok, JsError> {
        self.bump(); // opening '/'
        let mut pattern: Vec<u8> = Vec::new();
        let mut in_class = false;
        loop {
            let Some(ch) = self.bump() else {
                return self.err("unterminated regex literal");
            };
            match ch {
                b'\n' | b'\r' => return self.err("unterminated regex literal"),
                b'\\' => {
                    pattern.push(b'\\');
                    let Some(next) = self.bump() else {
                        return self.err("unterminated regex literal");
                    };
                    pattern.push(next);
                }
                b'[' => {
                    in_class = true;
                    pattern.push(ch);
                }
                b']' => {
                    in_class = false;
                    pattern.push(ch);
                }
                b'/' if !in_class => break,
                other => pattern.push(other),
            }
        }
        let mut flags = String::new();
        while let Some(ch) = self.peek(0) {
            if ch.is_ascii_alphabetic() {
                flags.push(self.bump().unwrap() as char);
            } else {
                break;
            }
        }
        let pattern = String::from_utf8(pattern)
            .map_err(|_| self.err_msg("invalid utf-8 in regex literal"))?;
        Ok(Tok::Regex { pattern, flags })
    }

    fn read_number(&mut self, first: u8) -> Result<Tok, JsError> {
        // Radix literals: 0x/0X hex, 0b/0B binary, 0o/0O octal, with `_` digit
        // separators (job 00000069). A malformed literal is a clear lex error
        // instead of a silent `0` followed by an identifier.
        if first == b'0' {
            if let Some(tag) = self.peek(1) {
                let radix = match tag {
                    b'x' | b'X' => Some(16u32),
                    b'b' | b'B' => Some(2),
                    b'o' | b'O' => Some(8),
                    _ => None,
                };
                if let Some(radix) = radix {
                    let prefix = tag as char;
                    self.bump(); // `0`
                    self.bump(); // tag
                    let mut digits = String::new();
                    let mut last_was_sep = false;
                    while let Some(ch) = self.peek(0) {
                        if ch == b'_' {
                            if digits.is_empty() || last_was_sep {
                                return self.err(format!(
                                    "invalid numeric separator in 0{prefix} literal"
                                ));
                            }
                            last_was_sep = true;
                            self.bump();
                            continue;
                        }
                        if (ch as char).is_digit(radix) {
                            digits.push(ch as char);
                            last_was_sep = false;
                            self.bump();
                        } else {
                            break;
                        }
                    }
                    if digits.is_empty() || last_was_sep {
                        return self.err(format!("malformed 0{prefix} literal"));
                    }
                    if let Some(ch) = self.peek(0) {
                        if ch.is_ascii_alphanumeric() || ch == b'_' {
                            return self.err(format!(
                                "invalid digit `{}` in 0{prefix} literal",
                                ch as char
                            ));
                        }
                    }
                    if self.peek(0) == Some(b'n') {
                        self.bump();
                        let value = u128::from_str_radix(&digits, radix).map_err(|_| {
                            self.err_msg(format!(
                                "malformed 0{prefix} literal 0{prefix}{digits}n"
                            ))
                        })?;
                        return Ok(Tok::BigInt(value.to_string()));
                    }
                    let value = u64::from_str_radix(&digits, radix).map_err(|_| {
                        self.err_msg(format!("malformed 0{prefix} literal 0{prefix}{digits}"))
                    })?;
                    return Ok(Tok::Num(value as f64));
                }
            }
        }
        let mut text = String::new();
        text.push(first as char);
        self.bump(); // consume the peeked first byte
        let mut saw_dot = first == b'.';
        let mut saw_exp = false;
        let mut last_was_sep = false;
        let mut prev_digit = first.is_ascii_digit();
        while let Some(ch) = self.peek(0) {
            match ch {
                b'0'..=b'9' => {
                    text.push(self.bump().unwrap() as char);
                    last_was_sep = false;
                    prev_digit = true;
                }
                b'_' => {
                    if !prev_digit || last_was_sep {
                        return self.err(format!(
                            "invalid numeric separator in `{text}_`"
                        ));
                    }
                    last_was_sep = true;
                    prev_digit = false;
                    self.bump();
                }
                b'.' if !saw_dot && !saw_exp => {
                    saw_dot = true;
                    prev_digit = false;
                    last_was_sep = false;
                    text.push(self.bump().unwrap() as char);
                }
                b'e' | b'E' if !saw_exp && prev_digit => {
                    saw_exp = true;
                    prev_digit = false;
                    last_was_sep = false;
                    text.push(self.bump().unwrap() as char);
                    if matches!(self.peek(0), Some(b'+') | Some(b'-')) {
                        text.push(self.bump().unwrap() as char);
                    }
                }
                _ => break,
            }
        }
        if last_was_sep {
            return self.err("numeric literal ends with `_`");
        }
        if self.peek(0) == Some(b'n') {
            if saw_dot || saw_exp {
                return self.err(
                    "BigInt literal cannot have a decimal point or exponent",
                );
            }
            self.bump();
            let digits: String = text.chars().filter(|c| *c != '_').collect();
            if digits.is_empty() || !digits.chars().all(|c| c.is_ascii_digit()) {
                return self.err("malformed BigInt literal");
            }
            return Ok(Tok::BigInt(digits));
        }
        text.parse::<f64>()
            .map(|n| Tok::Num(n))
            .map_err(|_| self.err_msg(format!("bad number {text}")))
    }

    fn read_ident(&mut self, first: u8) -> String {
        let mut out = String::new();
        out.push(first as char);
        self.bump(); // consume the peeked first byte
        while let Some(ch) = self.peek(0) {
            if ch.is_ascii_alphanumeric() || ch == b'_' || ch == b'$' {
                out.push(self.bump().unwrap() as char);
            } else if ch >= 0x80 {
                // UTF-8 identifier byte: consume the sequence.
                let mut bytes = vec![self.bump().unwrap()];
                while let Some(next) = self.peek(0) {
                    if next >= 0x80 && next < 0xC0 && bytes.len() < 4 {
                        bytes.push(self.bump().unwrap());
                    } else {
                        break;
                    }
                }
                if let Ok(s) = std::str::from_utf8(&bytes) {
                    out.push_str(s);
                }
            } else {
                break;
            }
        }
        out
    }

    fn read_punct(&mut self) -> String {
        let three = [b'=', b'=', b'='];
        let _ = three;
        let rest: String = (0..4)
            .filter_map(|i| self.src.get(self.pos + i).copied().map(|c| c as char))
            .collect();
        for len in [4usize, 3, 2, 1] {
            let candidate: String = rest.chars().take(len).collect();
            let known4 = candidate == ">>>=";
            let known3 = matches!(candidate.as_str(), "===" | "!==" | "..." | "**=" | "<<=" | ">>=" | ">>>");
            let known2 = matches!(
                candidate.as_str(),
                "==" | "!=" | "<=" | ">=" | "&&" | "||" | "??" | "++" | "--"
                    | "+=" | "-=" | "*=" | "/=" | "%=" | "=>" | "**" | "<<" | ">>" | "&=" | "|=" | "^="
            ) || (candidate == "?." && !matches!(self.src.get(self.pos + 2), Some(c) if c.is_ascii_digit()));
            let known1 = matches!(
                candidate.as_str(),
                "+" | "-" | "*" | "/" | "%" | "=" | "<" | ">" | "!" | "?" | ":" | "." | ","
                    | ";" | "(" | ")" | "{" | "}" | "[" | "]" | "&" | "|" | "^" | "~"
            );
            let ok = match len {
                4 => known4,
                3 => known3,
                2 => known2,
                _ => known1,
            };
            if ok && self.src[self.pos..].len() >= len {
                for _ in 0..len {
                    self.bump();
                }
                return candidate;
            }
        }
        // Unknown character: consume one byte so the parser reports it.
        let ch = self.bump().unwrap_or('?' as u8);
        (ch as char).to_string()
    }

    pub fn tokenize_with_spans(&mut self) -> Result<Vec<(Tok, TokenSpan)>, JsError> {
        let mut tokens = Vec::new();
        loop {
            self.skip_ws_and_comments()?;
            let span = TokenSpan {
                line: self.line,
                column: self.column,
            };
            let Some(ch) = self.peek(0) else {
                tokens.push((Tok::Eof, span));
                return Ok(tokens);
            };
            let tok = match ch {
                b'"' | b'\'' => Tok::Str(self.read_string(ch)?),
                b'`' => Tok::Template(self.read_template()?),
                b'/' if Self::regex_allowed(&tokens) => self.read_regex()?,
                b'0'..=b'9' => self.read_number(ch)?,
                b'.' if self.peek(1).map(|c| c.is_ascii_digit()).unwrap_or(false) => {
                    self.read_number(ch)?
                }
                b'#' if self
                    .peek(1)
                    .map(|c| c.is_ascii_alphabetic() || c == b'_' || c == b'$' || c == b'#')
                    .unwrap_or(false) => Tok::Ident(self.read_ident(b'#')),
                b'a'..=b'z' | b'A'..=b'Z' | b'_' | b'$' => {
                    let word = self.read_ident(ch);
                    match keyword(&word) {
                        Some(kw) => Tok::Kw(kw),
                        None => Tok::Ident(word),
                    }
                }
                _ => Tok::Punct(self.read_punct()),
            };
            tokens.push((tok, span));
        }
    }

    pub fn tokenize(&mut self) -> Result<Vec<Tok>, JsError> {
        self.tokenize_with_spans()
            .map(|tokens| tokens.into_iter().map(|(tok, _)| tok).collect())
    }
}

/// Tokenize source into a token vector.
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn regex_literal_may_start_a_statement_after_a_control_flow_head() {
        for source in [
            "for (i = 0; i < n; i++) /^\\s*--/.test(s);",
            "if (a) /x/.test(s);",
            "while (a) /x/.test(s);",
        ] {
            let tokens = tokenize(source).expect(source);
            assert!(
                tokens.iter().any(|t| matches!(t, Tok::Regex { .. })),
                "{source}: {tokens:?}"
            );
        }
    }

    #[test]
    fn slash_after_an_expression_is_division_not_a_regex() {
        let tokens = tokenize("var r = (a + b) / 2;").expect("division");
        assert!(
            !tokens.iter().any(|t| matches!(t, Tok::Regex { .. })),
            "{tokens:?}"
        );
        assert!(
            tokens.iter().any(|t| matches!(t, Tok::Punct(p) if p == "/")),
            "{tokens:?}"
        );
    }
}

pub fn tokenize(source: &str) -> Result<Vec<Tok>, JsError> {
    Lexer::new(source).tokenize()
}

/// Tokenize source into tokens paired with their 1-based source spans.
pub fn tokenize_with_spans(source: &str) -> Result<Vec<(Tok, TokenSpan)>, JsError> {
    Lexer::new(source).tokenize_with_spans()
}
