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
    Break,
    Continue,
    Throw,
    Try,
    Catch,
    Finally,
    New,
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
    Ident(String),
    Kw(Kw),
    Punct(String),
    Eof,
}

pub struct Lexer<'a> {
    src: &'a [u8],
    pos: usize,
    line: usize,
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
        "break" => Kw::Break,
        "continue" => Kw::Continue,
        "throw" => Kw::Throw,
        "try" => Kw::Try,
        "catch" => Kw::Catch,
        "finally" => Kw::Finally,
        "new" => Kw::New,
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
        }
        Some(ch)
    }

    fn err<T>(&self, message: &str) -> Result<T, JsError> {
        Err(JsError::new(format!("lex error on line {}: {message}", self.line)))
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
                                JsError::new(format!("lex error on line {}: bad \\u hex", self.line))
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
                                JsError::new(format!("lex error on line {}: bad \\x hex", self.line))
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

    fn read_number(&mut self, first: u8) -> Result<f64, JsError> {
        let mut text = String::new();
        text.push(first as char);
        self.bump(); // consume the peeked first byte
        let mut saw_dot = first == b'.';
        let mut saw_exp = false;
        while let Some(ch) = self.peek(0) {
            match ch {
                b'0'..=b'9' => {
                    text.push(self.bump().unwrap() as char);
                }
                b'.' if !saw_dot && !saw_exp => {
                    saw_dot = true;
                    text.push(self.bump().unwrap() as char);
                }
                b'e' | b'E' if !saw_exp => {
                    saw_exp = true;
                    text.push(self.bump().unwrap() as char);
                    if matches!(self.peek(0), Some(b'+') | Some(b'-')) {
                        text.push(self.bump().unwrap() as char);
                    }
                }
                _ => break,
            }
        }
        text.parse::<f64>()
            .map_err(|_| JsError::new(format!("lex error on line {}: bad number {text}", self.line)))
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
        let rest: String = (0..3)
            .filter_map(|i| self.src.get(self.pos + i).copied().map(|c| c as char))
            .collect();
        for len in [3usize, 2, 1] {
            let candidate: String = rest.chars().take(len).collect();
            let known3 = matches!(candidate.as_str(), "===" | "!==" | "..." | "**=" | "<<=" | ">>=" | ">>>");
            let known2 = matches!(
                candidate.as_str(),
                "==" | "!=" | "<=" | ">=" | "&&" | "||" | "??" | "++" | "--"
                    | "+=" | "-=" | "*=" | "/=" | "%=" | "=>" | "**" | "<<" | ">>" | "&=" | "|=" | "^="
            );
            let known1 = matches!(
                candidate.as_str(),
                "+" | "-" | "*" | "/" | "%" | "=" | "<" | ">" | "!" | "?" | ":" | "." | ","
                    | ";" | "(" | ")" | "{" | "}" | "[" | "]" | "&" | "|" | "^" | "~"
            );
            let ok = match len {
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

    pub fn tokenize(&mut self) -> Result<Vec<Tok>, JsError> {
        let mut tokens = Vec::new();
        loop {
            self.skip_ws_and_comments()?;
            let Some(ch) = self.peek(0) else {
                tokens.push(Tok::Eof);
                return Ok(tokens);
            };
            let tok = match ch {
                b'"' | b'\'' => Tok::Str(self.read_string(ch)?),
                b'0'..=b'9' => Tok::Num(self.read_number(ch)?),
                b'.' if self.peek(1).map(|c| c.is_ascii_digit()).unwrap_or(false) => {
                    Tok::Num(self.read_number(ch)?)
                }
                b'a'..=b'z' | b'A'..=b'Z' | b'_' | b'$' => {
                    let word = self.read_ident(ch);
                    match keyword(&word) {
                        Some(kw) => Tok::Kw(kw),
                        None => Tok::Ident(word),
                    }
                }
                _ => Tok::Punct(self.read_punct()),
            };
            tokens.push(tok);
        }
    }
}

/// Tokenize source into a token vector.
pub fn tokenize(source: &str) -> Result<Vec<Tok>, JsError> {
    Lexer::new(source).tokenize()
}
