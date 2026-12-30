//! Recursive-descent parser for the `jawnjs` house subset (A4.6).
//!
//! Parses the lexer's tokens into [`Program`]/[`Stmt`]/[`Expr`]. It is
//! deliberately small: unsupported syntax is a contained parse error rather
//! than a panic, and source/token/depth budgets bound hostile input.

use crate::ast::*;
use crate::lexer::{tokenize_with_spans, Kw, TemplatePart as LexTemplatePart, Tok, TokenSpan};
use crate::JsError;
use std::sync::Arc;

/// Parse options bounding hostile input.
#[derive(Clone, Debug)]
pub struct ParseOptions {
    pub max_source_bytes: usize,
    pub max_tokens: usize,
    pub max_depth: usize,
}

impl Default for ParseOptions {
    fn default() -> ParseOptions {
        ParseOptions::house()
    }
}

impl ParseOptions {
    /// House script budget: large enough for the real Manager bundle
    /// (public/js/manager/bundle.js is ~3.4 MB / ~1.01M tokens, measured on the
    /// laptop 2026-12-25, job 00000271) while still bounding hostile input.
    pub fn house() -> ParseOptions {
        ParseOptions {
            max_source_bytes: 8_000_000,
            max_tokens: 2_000_000,
            max_depth: 128,
        }
    }

    /// Vendor bundle budget: bounded explicitly and more tightly than the
    /// house default; callers opt in by name when parsing vendored scripts.
    pub fn vendor() -> ParseOptions {
        ParseOptions {
            max_source_bytes: 2_000_000,
            max_tokens: 150_000,
            max_depth: 128,
        }
    }

    /// Explicit large-bundle budget for the few oversized vendor artifacts
    /// (pdf.worker.min.js 430,687 tokens, xlsx.full.min.js 256,788 tokens)
    /// measured by the A4.6 corpus follow-up (job 00000238).
    pub fn vendor_bundle() -> ParseOptions {
        ParseOptions {
            max_source_bytes: 16_000_000,
            max_tokens: 600_000,
            max_depth: 128,
        }
    }
}

pub struct Parser {
    tokens: Vec<Tok>,
    spans: Vec<TokenSpan>,
    pos: usize,
    depth: usize,
    max_depth: usize,
    /// Nesting inside an `async` function body (enables `await`).
    async_depth: usize,
    /// Nesting inside a `function*`/generator method (enables `yield`).
    generator_depth: usize,
}

fn kw_name(kw: Kw) -> &'static str {
    match kw {
        Kw::Var => "var",
        Kw::Let => "let",
        Kw::Const => "const",
        Kw::Function => "function",
        Kw::Return => "return",
        Kw::If => "if",
        Kw::Else => "else",
        Kw::While => "while",
        Kw::Do => "do",
        Kw::For => "for",
        Kw::Switch => "switch",
        Kw::Case => "case",
        Kw::Default => "default",
        Kw::Break => "break",
        Kw::Continue => "continue",
        Kw::Throw => "throw",
        Kw::Try => "try",
        Kw::Catch => "catch",
        Kw::Finally => "finally",
        Kw::New => "new",
        Kw::Class => "class",
        Kw::Extends => "extends",
        Kw::Super => "super",
        Kw::Typeof => "typeof",
        Kw::Void => "void",
        Kw::Delete => "delete",
        Kw::In => "in",
        Kw::Instanceof => "instanceof",
        Kw::This => "this",
        Kw::True => "true",
        Kw::False => "false",
        Kw::Null => "null",
    }
}

impl Parser {
    pub fn new(tokens: Vec<Tok>, max_depth: usize) -> Parser {
        Parser::new_with_spans(tokens, Vec::new(), max_depth)
    }

    pub fn new_with_spans(
        tokens: Vec<Tok>,
        spans: Vec<TokenSpan>,
        max_depth: usize,
    ) -> Parser {
        Parser {
            tokens,
            spans,
            pos: 0,
            depth: 0,
            max_depth,
            async_depth: 0,
            generator_depth: 0,
        }
    }

    fn peek(&self) -> &Tok {
        self.tokens.get(self.pos).unwrap_or(&Tok::Eof)
    }

    fn peek_at(&self, at: usize) -> &Tok {
        self.tokens.get(self.pos + at).unwrap_or(&Tok::Eof)
    }

    fn bump(&mut self) -> Tok {
        let tok = self.tokens.get(self.pos).cloned().unwrap_or(Tok::Eof);
        if self.pos < self.tokens.len() {
            self.pos += 1;
        }
        tok
    }

    fn span_at(&self, pos: usize) -> Option<TokenSpan> {
        self.spans.get(pos).copied().or_else(|| {
            if pos >= self.tokens.len() {
                self.spans.last().copied()
            } else {
                None
            }
        })
    }

    fn error_at_token(&self, pos: usize, message: impl Into<String>) -> JsError {
        let tok = self.tokens.get(pos).cloned().unwrap_or(Tok::Eof);
        let span = self.span_at(pos);
        let mut text = format!("parse error at token {} ({:?})", pos, tok);
        if let Some(span) = span {
            text.push_str(&format!(" (line {}, column {})", span.line, span.column));
        }
        text.push_str(": ");
        text.push_str(&message.into());
        let mut error = JsError::new(text);
        if let Some(span) = span {
            error = error.with_location(span.line, span.column);
        }
        if matches!(tok, Tok::Eof) {
            error = error.with_incomplete();
        }
        error
    }

    fn err<T>(&self, message: impl Into<String>) -> Result<T, JsError> {
        Err(self.error_at_token(self.pos, message))
    }

    fn enter(&mut self) -> Result<(), JsError> {
        self.depth += 1;
        if self.depth > self.max_depth {
            return Err(JsError::new("parse error: nesting depth budget exceeded"));
        }
        Ok(())
    }

    fn leave(&mut self) {
        self.depth = self.depth.saturating_sub(1);
    }

    fn at_punct(&self, value: &str) -> bool {
        matches!(self.peek(), Tok::Punct(p) if p == value)
    }

    fn at_kw(&self, kw: Kw) -> bool {
        matches!(self.peek(), Tok::Kw(k) if *k == kw)
    }

    fn at_ident(&self, value: &str) -> bool {
        matches!(self.peek(), Tok::Ident(name) if name == value)
    }

    fn eat_punct(&mut self, value: &str) -> bool {
        if self.at_punct(value) {
            self.bump();
            true
        } else {
            false
        }
    }

    fn expect_punct(&mut self, value: &str) -> Result<(), JsError> {
        if self.eat_punct(value) {
            Ok(())
        } else {
            self.err(format!("expected '{value}'"))
        }
    }

    fn expect_kw(&mut self, kw: Kw) -> Result<(), JsError> {
        if self.at_kw(kw) {
            self.bump();
            Ok(())
        } else {
            self.err(format!("expected keyword {}", kw_name(kw)))
        }
    }

    fn expect_ident(&mut self) -> Result<String, JsError> {
        let pos = self.pos;
        match self.bump() {
            Tok::Ident(name) => Ok(name),
            Tok::Kw(kw) => Ok(kw_name(kw).to_string()),
            other => Err(self.error_at_token(pos, format!("expected name, got {other:?}"))),
        }
    }

    /// Property name after `.` or in an object literal: identifiers,
    /// reserved words, strings and numbers are all valid keys.
    fn property_name(&mut self) -> Result<String, JsError> {
        let pos = self.pos;
        match self.bump() {
            Tok::Ident(name) => Ok(name),
            Tok::Kw(kw) => Ok(kw_name(kw).to_string()),
            Tok::Str(s) => Ok(s),
            Tok::Num(n) => Ok(number_to_key(n)),
            other => Err(self.error_at_token(pos, format!("expected property name, got {other:?}"))),
        }
    }

    fn skip_semicolon(&mut self) {
        self.eat_punct(";");
    }

    pub fn parse_program(&mut self) -> Result<Program, JsError> {
        let mut body = Vec::new();
        while !matches!(self.peek(), Tok::Eof) {
            if self.at_ident("import")
                && !matches!(self.peek_at(1), Tok::Punct(p) if p == "(" || p == ".")
            {
                body.push(self.parse_import_decl()?);
                continue;
            }
            if self.at_ident("export") {
                body.push(self.parse_export_decl()?);
                continue;
            }
            body.push(self.parse_statement()?);
        }
        Ok(Program { body })
    }

    fn binding_name(&mut self) -> Result<String, JsError> {
        let pos = self.pos;
        match self.bump() {
            Tok::Ident(name) => Ok(name),
            Tok::Kw(kw) => Ok(kw_name(kw).to_string()),
            other => Err(self.error_at_token(pos, format!("expected binding name, got {other:?}"))),
        }
    }

    fn exported_names_of_stmt(stmt: &Stmt) -> Vec<(String, String)> {
        match stmt {
            Stmt::Var(_, decls) => decls
                .iter()
                .map(|(name, _)| (name.clone(), name.clone()))
                .collect(),
            Stmt::Destructure { pattern, .. } => {
                let mut names = Vec::new();
                collect_pattern_names(pattern, &mut names);
                names.into_iter().map(|name| (name.clone(), name)).collect()
            }
            Stmt::Function { name, .. } | Stmt::Class { name, .. } => {
                vec![(name.clone(), name.clone())]
            }
            Stmt::Block(stmts) => {
                let mut out = Vec::new();
                for stmt in stmts {
                    out.extend(Self::exported_names_of_stmt(stmt));
                }
                out
            }
            _ => Vec::new(),
        }
    }

    fn parse_import_decl(&mut self) -> Result<Stmt, JsError> {
        self.bump(); // import
        if let Tok::Str(source) = self.peek().clone() {
            self.bump();
            self.skip_semicolon();
            return Ok(Stmt::Import {
                source,
                default_binding: None,
                namespace: None,
                named: Vec::new(),
            });
        }
        let mut default_binding = None;
        let mut namespace = None;
        let mut named = Vec::new();
        if !self.at_punct("{") && !self.at_punct("*") {
            default_binding = Some(self.binding_name()?);
            self.eat_punct(",");
        }
        if self.eat_punct("*") {
            if self.at_ident("as") {
                self.bump();
                namespace = Some(self.binding_name()?);
            } else {
                return self.err("import * needs `as`");
            }
        } else if self.eat_punct("{") {
            while !self.at_punct("}") {
                let imported = self.binding_name()?;
                let local = if self.at_ident("as") {
                    self.bump();
                    self.binding_name()?
                } else {
                    imported.clone()
                };
                named.push((imported, local));
                if !self.eat_punct(",") {
                    break;
                }
            }
            self.expect_punct("}")?;
        }
        if self.at_ident("from") {
            self.bump();
        } else {
            return self.err("import needs `from`");
        }
        let source = {
            let pos = self.pos;
            match self.bump() {
                Tok::Str(source) => source,
                other => {
                    return Err(self.error_at_token(
                        pos,
                        format!("expected module specifier string, got {other:?}"),
                    ))
                }
            }
        };
        self.skip_semicolon();
        Ok(Stmt::Import {
            source,
            default_binding,
            namespace,
            named,
        })
    }

    fn parse_export_decl(&mut self) -> Result<Stmt, JsError> {
        self.bump(); // export
        if self.at_kw(Kw::Default) {
            self.bump();
            if self.at_kw(Kw::Class) {
                if matches!(self.peek_at(1), Tok::Ident(_)) {
                    let decl = self.parse_class()?;
                    return Ok(Stmt::ExportDefaultDecl(Box::new(decl)));
                }
                let expr = self.parse_class_expr()?;
                self.skip_semicolon();
                return Ok(Stmt::ExportDefaultExpr(expr));
            }
            if self.at_kw(Kw::Function)
                || (self.at_ident("async") && matches!(self.peek_at(1), Tok::Kw(Kw::Function)))
            {
                let is_async = if self.at_ident("async") {
                    self.bump();
                    true
                } else {
                    false
                };
                self.expect_kw(Kw::Function)?;
                let generator = self.eat_punct("*");
                if matches!(self.peek(), Tok::Ident(_)) {
                    let name = self.expect_ident()?;
                    let params = self.parse_params()?;
                    let body = self.parse_function_body(is_async, generator)?;
                    let decl = Stmt::Function {
                        name,
                        params: Arc::new(params),
                        body: Arc::new(body),
                        is_async,
                        generator,
                    };
                    return Ok(Stmt::ExportDefaultDecl(Box::new(decl)));
                }
                let params = self.parse_params()?;
                let body = self.parse_function_body(is_async, generator)?;
                self.skip_semicolon();
                return Ok(Stmt::ExportDefaultExpr(Expr::Function {
                    name: None,
                    params: Arc::new(params),
                    body: Arc::new(body),
                    is_async,
                    generator,
                }));
            }
            let expr = self.parse_assignment()?;
            self.skip_semicolon();
            return Ok(Stmt::ExportDefaultExpr(expr));
        }
        if self.at_kw(Kw::Var) || self.at_kw(Kw::Let) || self.at_kw(Kw::Const) {
            let decl = self.parse_var_decl()?;
            let names = Self::exported_names_of_stmt(&decl);
            return Ok(Stmt::ExportDecl {
                decl: Box::new(decl),
                names,
            });
        }
        if self.at_kw(Kw::Function)
            || (self.at_ident("async") && matches!(self.peek_at(1), Tok::Kw(Kw::Function)))
        {
            let decl = self.parse_function_decl()?;
            let names = Self::exported_names_of_stmt(&decl);
            return Ok(Stmt::ExportDecl {
                decl: Box::new(decl),
                names,
            });
        }
        if self.at_kw(Kw::Class) {
            let decl = self.parse_class()?;
            let names = Self::exported_names_of_stmt(&decl);
            return Ok(Stmt::ExportDecl {
                decl: Box::new(decl),
                names,
            });
        }
        if self.eat_punct("*") {
            let namespace = if self.at_ident("as") {
                self.bump();
                Some(self.binding_name()?)
            } else {
                None
            };
            if self.at_ident("from") {
                self.bump();
            } else {
                return self.err("export * needs `from`");
            }
            let source = {
                let pos = self.pos;
                match self.bump() {
                    Tok::Str(source) => source,
                    other => {
                        return Err(self.error_at_token(
                            pos,
                            format!("expected module specifier string, got {other:?}"),
                        ))
                    }
                }
            };
            self.skip_semicolon();
            return Ok(Stmt::ExportAll { source, namespace });
        }
        if self.eat_punct("{") {
            let mut entries = Vec::new();
            while !self.at_punct("}") {
                let local = self.binding_name()?;
                let exported = if self.at_ident("as") {
                    self.bump();
                    self.binding_name()?
                } else {
                    local.clone()
                };
                entries.push((local, exported));
                if !self.eat_punct(",") {
                    break;
                }
            }
            self.expect_punct("}")?;
            let source = if self.at_ident("from") {
                self.bump();
                let pos = self.pos;
                match self.bump() {
                    Tok::Str(source) => Some(source),
                    other => {
                        return Err(self.error_at_token(
                            pos,
                            format!("expected module specifier string, got {other:?}"),
                        ))
                    }
                }
            } else {
                None
            };
            self.skip_semicolon();
            return Ok(Stmt::ExportNamed { source, entries });
        }
        self.err("unsupported export form")
    }

    fn parse_block_body(&mut self) -> Result<Vec<Stmt>, JsError> {
        self.expect_punct("{")?;
        let mut stmts = Vec::new();
        while !self.at_punct("}") && !matches!(self.peek(), Tok::Eof) {
            stmts.push(self.parse_statement()?);
        }
        self.expect_punct("}")?;
        Ok(stmts)
    }

    fn parse_statement(&mut self) -> Result<Stmt, JsError> {
        self.enter()?;
        let result = self.parse_statement_inner();
        self.leave();
        result
    }

    fn parse_statement_inner(&mut self) -> Result<Stmt, JsError> {
        if matches!(self.peek(), Tok::Eof) {
            return self.err("unexpected end of input");
        }
        if self.at_punct(";") {
            self.bump();
            return Ok(Stmt::Empty);
        }
        if self.at_punct("{") {
            return Ok(Stmt::Block(self.parse_block_body()?));
        }
        if self.at_kw(Kw::Var) || self.at_kw(Kw::Let) || self.at_kw(Kw::Const) {
            return self.parse_var_decl();
        }
        if self.at_kw(Kw::Function)
            || (self.at_ident("async") && matches!(self.peek_at(1), Tok::Kw(Kw::Function)))
        {
            return self.parse_function_decl();
        }
        if self.at_kw(Kw::Class) {
            return self.parse_class();
        }
        // `label: statement` (job 00000071).
        if matches!(self.peek(), Tok::Ident(_)) && matches!(self.peek_at(1), Tok::Punct(p) if p == ":") {
            let label = match self.bump() {
                Tok::Ident(name) => name,
                _ => unreachable!(),
            };
            self.bump();
            let body = Box::new(self.parse_statement()?);
            return Ok(Stmt::Label(label, body));
        }
        if self.at_kw(Kw::Return) {
            self.bump();
            let value = if self.at_punct(";") || self.at_punct("}") || matches!(self.peek(), Tok::Eof) {
                None
            } else {
                Some(self.parse_expression()?)
            };
            self.skip_semicolon();
            return Ok(Stmt::Return(value));
        }
        if self.at_kw(Kw::If) {
            return self.parse_if();
        }
        if self.at_kw(Kw::While) {
            self.bump();
            self.expect_punct("(")?;
            let test = self.parse_expression()?;
            self.expect_punct(")")?;
            let body = Box::new(self.parse_statement()?);
            return Ok(Stmt::While { test, body });
        }
        if self.at_kw(Kw::Do) {
            self.bump();
            let body = Box::new(self.parse_statement()?);
            self.expect_kw(Kw::While)?;
            self.expect_punct("(")?;
            let test = self.parse_expression()?;
            self.expect_punct(")")?;
            self.skip_semicolon();
            return Ok(Stmt::DoWhile { body, test });
        }
        if self.at_kw(Kw::For) {
            return self.parse_for();
        }
        if self.at_kw(Kw::Switch) {
            return self.parse_switch();
        }
        if self.at_kw(Kw::Break) {
            self.bump();
            if matches!(self.peek(), Tok::Ident(_)) {
                self.bump();
            }
            self.skip_semicolon();
            return Ok(Stmt::Break);
        }
        if self.at_kw(Kw::Continue) {
            self.bump();
            if matches!(self.peek(), Tok::Ident(_)) {
                self.bump();
            }
            self.skip_semicolon();
            return Ok(Stmt::Continue);
        }
        if self.at_kw(Kw::Throw) {
            self.bump();
            let expr = self.parse_expression()?;
            self.skip_semicolon();
            return Ok(Stmt::Throw(expr));
        }
        if self.at_kw(Kw::Try) {
            return self.parse_try();
        }

        let expr = self.parse_expression()?;
        self.skip_semicolon();
        Ok(Stmt::Expr(expr))
    }

    fn parse_class(&mut self) -> Result<Stmt, JsError> {
        self.expect_kw(Kw::Class)?;
        let name = self.expect_ident()?;
        let super_class = if self.at_kw(Kw::Extends) {
            self.bump();
            Some(self.parse_unary()?)
        } else {
            None
        };
        let (methods, fields) = self.parse_class_members()?;
        Ok(Stmt::Class {
            name,
            super_class,
            methods,
            fields,
        })
    }

    fn parse_class_expr(&mut self) -> Result<Expr, JsError> {
        self.expect_kw(Kw::Class)?;
        let name = if let Tok::Ident(name) = self.peek().clone() {
            self.bump();
            Some(name)
        } else {
            None
        };
        let super_class = if self.at_kw(Kw::Extends) {
            self.bump();
            Some(Box::new(self.parse_unary()?))
        } else {
            None
        };
        let (methods, fields) = self.parse_class_members()?;
        Ok(Expr::Class {
            name,
            super_class,
            methods,
            fields,
        })
    }

    fn parse_class_members(&mut self) -> Result<(Vec<ClassMethod>, Vec<ClassField>), JsError> {
        self.expect_punct("{")?;
        let mut methods = Vec::new();
        let mut fields = Vec::new();
        while !self.at_punct("}") && !matches!(self.peek(), Tok::Eof) {
            if self.eat_punct(";") {
                continue;
            }
            let mut is_static = false;
            if self.at_ident("static")
                && !matches!(
                    self.peek_at(1),
                    Tok::Punct(p) if p == "(" || p == "=" || p == ";" || p == "}"
                )
            {
                self.bump();
                is_static = true;
            }
            let is_async = self.at_ident("async")
                && (matches!(self.peek_at(1), Tok::Punct(p) if p == "*" || p == "[")
                    || (matches!(
                        self.peek_at(1),
                        Tok::Ident(_) | Tok::Kw(_) | Tok::Str(_) | Tok::Num(_)
                    ) && !matches!(
                        self.peek_at(2),
                        Tok::Punct(p) if p == "=" || p == ";" || p == "}"
                    )));
            if is_async {
                self.bump();
            }
            let generator = self.eat_punct("*");
            let mut kind = ClassMethodKind::Method;
            if (self.at_ident("get") || self.at_ident("set"))
                && (matches!(self.peek_at(1), Tok::Punct(p) if p == "[")
                    || (matches!(
                        self.peek_at(1),
                        Tok::Ident(_) | Tok::Kw(_) | Tok::Str(_) | Tok::Num(_)
                    ) && matches!(self.peek_at(2), Tok::Punct(p) if p == "(")))
            {
                let getter = self.at_ident("get");
                self.bump();
                kind = if getter {
                    ClassMethodKind::Getter
                } else {
                    ClassMethodKind::Setter
                };
            }
            // Computed class member name: `[expr]() {}`, `get [expr]()` or
            // `[expr] = value` (job 00000892). The expression is evaluated once
            // when the class is defined, not per instance.
            let (name, computed) = if self.at_punct("[") {
                self.bump();
                let expr = self.parse_assignment()?;
                self.expect_punct("]")?;
                (String::new(), Some(expr))
            } else {
                (self.property_name()?, None)
            };
            if self.at_punct("(") {
                let params = self.parse_params()?;
                let body = self.parse_function_body(is_async, generator)?;
                if name == "constructor"
                    && computed.is_none()
                    && !is_static
                    && kind == ClassMethodKind::Method
                {
                    kind = ClassMethodKind::Constructor;
                }
                methods.push(ClassMethod {
                    name,
                    computed,
                    kind,
                    is_static,
                    is_async,
                    generator,
                    params,
                    body,
                });
            } else {
                let init = if self.eat_punct("=") {
                    Some(self.parse_assignment()?)
                } else {
                    None
                };
                self.skip_semicolon();
                fields.push(ClassField {
                    name,
                    computed,
                    is_static,
                    init,
                });
            }
        }
        self.expect_punct("}")?;
        Ok((methods, fields))
    }

    fn parse_function_body(
        &mut self,
        is_async: bool,
        generator: bool,
    ) -> Result<Vec<Stmt>, JsError> {
        if is_async {
            self.async_depth += 1;
        }
        if generator {
            self.generator_depth += 1;
        }
        let body = self.parse_block_body();
        if is_async {
            self.async_depth = self.async_depth.saturating_sub(1);
        }
        if generator {
            self.generator_depth = self.generator_depth.saturating_sub(1);
        }
        body
    }

    fn parse_var_decl(&mut self) -> Result<Stmt, JsError> {
        let kind = if self.at_kw(Kw::Var) {
            self.bump();
            VarKind::Var
        } else if self.at_kw(Kw::Let) {
            self.bump();
            VarKind::Let
        } else {
            self.bump();
            VarKind::Const
        };
        let mut decls = Vec::new();
        let mut stmts = Vec::new();
        let mut saw_pattern = false;
        loop {
            if self.at_punct("[") || self.at_punct("{") {
                saw_pattern = true;
                if !decls.is_empty() {
                    stmts.push(Stmt::Var(kind, std::mem::take(&mut decls)));
                }
                let pattern = self.parse_pattern()?;
                self.expect_punct("=")?;
                let init = self.parse_assignment()?;
                stmts.push(Stmt::Destructure { kind, pattern, init });
            } else {
                let name = self.expect_ident()?;
                let init = if self.eat_punct("=") {
                    Some(self.parse_assignment()?)
                } else {
                    None
                };
                decls.push((name, init));
            }
            if !self.eat_punct(",") {
                break;
            }
        }
        self.skip_semicolon();
        if !saw_pattern {
            return Ok(Stmt::Var(kind, decls));
        }
        if !decls.is_empty() {
            stmts.push(Stmt::Var(kind, decls));
        }
        if stmts.len() == 1 {
            return Ok(stmts.pop().unwrap());
        }
        Ok(Stmt::Block(stmts))
    }

    fn parse_pattern(&mut self) -> Result<Pattern, JsError> {
        if self.eat_punct("...") {
            // Rest in destructuring: `[...rest]` / `{ a, ...rest }`.
            let inner = self.parse_pattern()?;
            return Ok(Pattern::Rest(Box::new(inner)));
        }
        if self.eat_punct("[") {
            let mut items = Vec::new();
            loop {
                if self.at_punct("]") {
                    break;
                }
                if self.eat_punct(",") {
                    items.push(Pattern::Hole);
                    continue;
                }
                let mut item = self.parse_pattern()?;
                if self.eat_punct("=") {
                    let default = self.parse_assignment()?;
                    item = Pattern::Default(Box::new(item), Box::new(default));
                }
                items.push(item);
                if !self.eat_punct(",") {
                    break;
                }
            }
            self.expect_punct("]")?;
            Ok(Pattern::Array(items))
        } else if self.eat_punct("{") {
            let mut entries = Vec::new();
            while !self.at_punct("}") {
                if self.eat_punct("...") {
                    let rest = self.parse_pattern()?;
                    let key = match &rest {
                        Pattern::Ident(name) => name.clone(),
                        _ => {
                            return self
                                .err("rest element of an object pattern must be an identifier")
                        }
                    };
                    entries.push((key, Pattern::Rest(Box::new(rest))));
                    if !self.eat_punct(",") {
                        break;
                    }
                    continue;
                }
                let key = self.property_name()?;
                let mut pattern = if self.eat_punct(":") {
                    self.parse_pattern()?
                } else {
                    Pattern::Ident(key.clone())
                };
                if self.eat_punct("=") {
                    let default = self.parse_assignment()?;
                    pattern = Pattern::Default(Box::new(pattern), Box::new(default));
                }
                entries.push((key, pattern));
                if !self.eat_punct(",") {
                    break;
                }
            }
            self.expect_punct("}")?;
            Ok(Pattern::Object(entries))
        } else {
            Ok(Pattern::Ident(self.expect_ident()?))
        }
    }

    fn parse_function_decl(&mut self) -> Result<Stmt, JsError> {
        let is_async = if self.at_ident("async") {
            self.bump();
            true
        } else {
            false
        };
        self.expect_kw(Kw::Function)?;
        let generator = self.eat_punct("*");
        let name = self.expect_ident()?;
        let params = self.parse_params()?;
        let body = self.parse_function_body(is_async, generator)?;
        Ok(Stmt::Function {
            name,
            params: Arc::new(params),
            body: Arc::new(body),
            is_async,
            generator,
        })
    }

    fn parse_function_expr(&mut self, is_async: bool) -> Result<Expr, JsError> {
        self.expect_kw(Kw::Function)?;
        let generator = self.eat_punct("*");
        let name = if let Tok::Ident(n) = self.peek().clone() {
            self.bump();
            Some(n)
        } else {
            None
        };
        let params = self.parse_params()?;
        let body = self.parse_function_body(is_async, generator)?;
        Ok(Expr::Function {
            name,
            params: Arc::new(params),
            body: Arc::new(body),
            is_async,
            generator,
        })
    }

    fn parse_params(&mut self) -> Result<Vec<Param>, JsError> {
        self.expect_punct("(")?;
        let mut params = Vec::new();
        while !self.at_punct(")") {
            if self.eat_punct("...") {
                params.push(Param::Rest(self.expect_ident()?));
                break;
            }
            if self.at_punct("[") || self.at_punct("{") {
                let pattern = self.parse_pattern()?;
                let default = if self.eat_punct("=") {
                    Some(self.parse_assignment()?)
                } else {
                    None
                };
                params.push(Param::Pattern(pattern, default));
            } else {
                let name = self.expect_ident()?;
                if self.eat_punct("=") {
                    let default = self.parse_assignment()?;
                    params.push(Param::Default(name, default));
                } else {
                    params.push(Param::Name(name));
                }
            }
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct(")")?;
        Ok(params)
    }

    fn parse_if(&mut self) -> Result<Stmt, JsError> {
        self.expect_kw(Kw::If)?;
        self.expect_punct("(")?;
        let test = self.parse_expression()?;
        self.expect_punct(")")?;
        let then = Box::new(self.parse_statement()?);
        let els = if self.at_kw(Kw::Else) {
            self.bump();
            Some(Box::new(self.parse_statement()?))
        } else {
            None
        };
        Ok(Stmt::If { test, then, els })
    }

    fn parse_for(&mut self) -> Result<Stmt, JsError> {
        self.expect_kw(Kw::For)?;
        let is_await = if self.at_ident("await") {
            self.bump();
            if self.async_depth == 0 {
                return self.err("for await is only valid inside an async function");
            }
            true
        } else {
            false
        };
        self.expect_punct("(")?;
        if let Some(stmt) = self.try_parse_for_each(is_await)? {
            return Ok(stmt);
        }
        if is_await {
            return self.err("for await must iterate with `of`");
        }
        let init = if self.at_punct(";") {
            None
        } else if self.at_kw(Kw::Var) || self.at_kw(Kw::Let) || self.at_kw(Kw::Const) {
            let kind = if self.at_kw(Kw::Var) {
                self.bump();
                VarKind::Var
            } else if self.at_kw(Kw::Let) {
                self.bump();
                VarKind::Let
            } else {
                self.bump();
                VarKind::Const
            };
            let mut decls = Vec::new();
            loop {
                let name = self.expect_ident()?;
                let init_expr = if self.eat_punct("=") {
                    Some(self.parse_assignment()?)
                } else {
                    None
                };
                decls.push((name, init_expr));
                if !self.eat_punct(",") {
                    break;
                }
            }
            Some(ForInit::Var(kind, decls))
        } else {
            Some(ForInit::Expr(self.parse_expression()?))
        };
        self.expect_punct(";")?;
        let test = if self.at_punct(";") {
            None
        } else {
            Some(self.parse_expression()?)
        };
        self.expect_punct(";")?;
        let update = if self.at_punct(")") {
            None
        } else {
            Some(self.parse_expression()?)
        };
        self.expect_punct(")")?;
        let body = Box::new(self.parse_statement()?);
        Ok(Stmt::For {
            init,
            test,
            update,
            body,
        })
    }

    fn try_parse_for_each(&mut self, is_await: bool) -> Result<Option<Stmt>, JsError> {
        let saved = self.pos;
        let decl = if self.at_kw(Kw::Var) {
            self.bump();
            Some(VarKind::Var)
        } else if self.at_kw(Kw::Let) {
            self.bump();
            Some(VarKind::Let)
        } else if self.at_kw(Kw::Const) {
            self.bump();
            Some(VarKind::Const)
        } else {
            None
        };
        let target = match self.parse_pattern() {
            Ok(pattern) => pattern,
            Err(_) => {
                self.pos = saved;
                return Ok(None);
            }
        };
        let kind = if self.at_kw(Kw::In) {
            self.bump();
            if is_await {
                return self.err("for await must iterate with `of`");
            }
            ForEachKind::In
        } else if self.at_ident("of") {
            self.bump();
            if is_await {
                ForEachKind::OfAwait
            } else {
                ForEachKind::Of
            }
        } else {
            self.pos = saved;
            return Ok(None);
        };
        let iterable = self.parse_expression()?;
        self.expect_punct(")")?;
        let body = Box::new(self.parse_statement()?);
        Ok(Some(Stmt::ForEach {
            kind,
            decl,
            target,
            iterable,
            body,
        }))
    }

    fn parse_switch(&mut self) -> Result<Stmt, JsError> {
        self.expect_kw(Kw::Switch)?;
        self.expect_punct("(")?;
        let test = self.parse_expression()?;
        self.expect_punct(")")?;
        self.expect_punct("{")?;
        let mut cases = Vec::new();
        while !self.at_punct("}") {
            let label = if self.at_kw(Kw::Case) {
                self.bump();
                let expr = self.parse_expression()?;
                self.expect_punct(":")?;
                Some(expr)
            } else if self.at_kw(Kw::Default) {
                self.bump();
                self.expect_punct(":")?;
                None
            } else {
                return self.err("expected case or default in switch");
            };
            let mut body = Vec::new();
            while !self.at_punct("}") && !self.at_kw(Kw::Case) && !self.at_kw(Kw::Default) {
                body.push(self.parse_statement()?);
            }
            cases.push(SwitchCase { test: label, body });
        }
        self.expect_punct("}")?;
        Ok(Stmt::Switch { test, cases })
    }

    fn parse_try(&mut self) -> Result<Stmt, JsError> {
        self.expect_kw(Kw::Try)?;
        let body = self.parse_block_body()?;
        let mut catch = None;
        let mut finally = None;
        if self.at_kw(Kw::Catch) {
            self.bump();
            let param = if self.eat_punct("(") {
                let name = if self.at_punct(")") {
                    None
                } else {
                    Some(self.expect_ident()?)
                };
                self.expect_punct(")")?;
                name
            } else {
                None
            };
            let block = self.parse_block_body()?;
            catch = Some((param, block));
        }
        if self.at_kw(Kw::Finally) {
            self.bump();
            finally = Some(self.parse_block_body()?);
        }
        if catch.is_none() && finally.is_none() {
            return self.err("try needs catch or finally");
        }
        Ok(Stmt::Try {
            body,
            catch,
            finally,
        })
    }

    // ----- expressions -------------------------------------------------

    fn parse_expression(&mut self) -> Result<Expr, JsError> {
        let first = self.parse_assignment()?;
        if self.at_punct(",") {
            let mut items = vec![first];
            while self.eat_punct(",") {
                if self.at_punct(";") || self.at_punct(")") || self.at_punct("]") {
                    break;
                }
                items.push(self.parse_assignment()?);
            }
            return Ok(Expr::Sequence(items));
        }
        Ok(first)
    }

    fn parse_assignment(&mut self) -> Result<Expr, JsError> {
        let left = self.parse_conditional()?;
        let logical_op = if (self.at_punct("||") || self.at_punct("&&") || self.at_punct("??"))
            && matches!(self.peek_at(1), Tok::Punct(p) if p == "=")
        {
            let operator = match self.peek() {
                Tok::Punct(p) => p.clone(),
                _ => unreachable!(),
            };
            self.bump();
            self.bump();
            Some(match operator.as_str() {
                "||" => AssignOp::Or,
                "&&" => AssignOp::And,
                _ => AssignOp::Nullish,
            })
        } else {
            None
        };
        let op = if logical_op.is_some() {
            logical_op
        } else if self.at_punct("=") {
            Some(AssignOp::Set)
        } else if self.at_punct("+=") {
            Some(AssignOp::Add)
        } else if self.at_punct("-=") {
            Some(AssignOp::Sub)
        } else if self.at_punct("*=") {
            Some(AssignOp::Mul)
        } else if self.at_punct("/=") {
            Some(AssignOp::Div)
        } else if self.at_punct("%=") {
            Some(AssignOp::Rem)
        } else if self.at_punct("**=") {
            Some(AssignOp::Exp)
        } else if self.at_punct("&=") {
            Some(AssignOp::BitAnd)
        } else if self.at_punct("|=") {
            Some(AssignOp::BitOr)
        } else if self.at_punct("^=") {
            Some(AssignOp::BitXor)
        } else if self.at_punct("<<=") {
            Some(AssignOp::Shl)
        } else if self.at_punct(">>=") {
            Some(AssignOp::Shr)
        } else if self.at_punct(">>>=") {
            Some(AssignOp::UShr)
        } else {
            None
        };
        if let Some(op) = op {
            if matches!(left, Expr::Array(_) | Expr::Object(_)) {
                // Destructuring assignment expression: `[a, b] = ...` or
                // `({ a } = ...)` (job 00000892). Only plain assignment targets
                // are valid; the runtime walks the pattern and assigns each slot.
                if op != AssignOp::Set {
                    return self.err("invalid assignment target");
                }
                self.bump();
                let value = self.parse_assignment()?;
                return Ok(Expr::Assign {
                    op,
                    target: Box::new(left),
                    value: Box::new(value),
                });
            }
            if !matches!(left, Expr::Ident(_) | Expr::Member { .. } | Expr::OptionalMember { .. }) {
                return self.err("invalid assignment target");
            }
            if logical_op.is_none() {
                self.bump();
            }
            let value = self.parse_assignment()?;
            return Ok(Expr::Assign {
                op,
                target: Box::new(left),
                value: Box::new(value),
            });
        }
        Ok(left)
    }

    fn parse_conditional(&mut self) -> Result<Expr, JsError> {
        let test = self.parse_or()?;
        if self.eat_punct("?") {
            let then = self.parse_assignment()?;
            self.expect_punct(":")?;
            let els = self.parse_assignment()?;
            return Ok(Expr::Conditional {
                test: Box::new(test),
                then: Box::new(then),
                els: Box::new(els),
            });
        }
        Ok(test)
    }

    fn parse_or(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_and()?;
        loop {
            let op = if self.at_punct("||")
                && !matches!(self.peek_at(1), Tok::Punct(p) if p == "=")
            {
                LogOp::Or
            } else if self.at_punct("??")
                && !matches!(self.peek_at(1), Tok::Punct(p) if p == "=")
            {
                LogOp::Nullish
            } else {
                break;
            };
            self.bump();
            let right = self.parse_and()?;
            left = Expr::Logical {
                op,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_and(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_bit_or()?;
        while self.at_punct("&&")
            && !matches!(self.peek_at(1), Tok::Punct(p) if p == "=")
        {
            self.bump();
            let right = self.parse_bit_or()?;
            left = Expr::Logical {
                op: LogOp::And,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_bit_or(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_bit_xor()?;
        while self.at_punct("|") {
            self.bump();
            let right = self.parse_bit_xor()?;
            left = Expr::Binary {
                op: BinOp::BitOr,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_bit_xor(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_bit_and()?;
        while self.at_punct("^") {
            self.bump();
            let right = self.parse_bit_and()?;
            left = Expr::Binary {
                op: BinOp::BitXor,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_bit_and(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_equality()?;
        while self.at_punct("&") {
            self.bump();
            let right = self.parse_equality()?;
            left = Expr::Binary {
                op: BinOp::BitAnd,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_equality(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_relational()?;
        loop {
            let op = if self.at_punct("===") {
                BinOp::StrictEq
            } else if self.at_punct("!==") {
                BinOp::StrictNe
            } else if self.at_punct("==") {
                BinOp::Eq
            } else if self.at_punct("!=") {
                BinOp::Ne
            } else {
                break;
            };
            self.bump();
            let right = self.parse_relational()?;
            left = Expr::Binary {
                op,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_relational(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_shift()?;
        loop {
            let op = if self.at_punct("<=") {
                BinOp::Le
            } else if self.at_punct(">=") {
                BinOp::Ge
            } else if self.at_punct("<") {
                BinOp::Lt
            } else if self.at_punct(">") {
                BinOp::Gt
            } else if self.at_kw(Kw::In) {
                BinOp::In
            } else if self.at_kw(Kw::Instanceof) {
                BinOp::InstanceOf
            } else {
                break;
            };
            self.bump();
            let right = self.parse_shift()?;
            left = Expr::Binary {
                op,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_shift(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_additive()?;
        loop {
            let op = if self.at_punct("<<") {
                BinOp::Shl
            } else if self.at_punct(">>>") {
                BinOp::UShr
            } else if self.at_punct(">>") {
                BinOp::Shr
            } else {
                break;
            };
            self.bump();
            let right = self.parse_additive()?;
            left = Expr::Binary {
                op,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_additive(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_multiplicative()?;
        loop {
            let op = if self.at_punct("+") {
                BinOp::Add
            } else if self.at_punct("-") {
                BinOp::Sub
            } else {
                break;
            };
            self.bump();
            let right = self.parse_multiplicative()?;
            left = Expr::Binary {
                op,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_multiplicative(&mut self) -> Result<Expr, JsError> {
        let mut left = self.parse_exponent()?;
        loop {
            let op = if self.at_punct("*") {
                BinOp::Mul
            } else if self.at_punct("/") {
                BinOp::Div
            } else if self.at_punct("%") {
                BinOp::Rem
            } else {
                break;
            };
            self.bump();
            let right = self.parse_exponent()?;
            left = Expr::Binary {
                op,
                left: Box::new(left),
                right: Box::new(right),
            };
        }
        Ok(left)
    }

    fn parse_exponent(&mut self) -> Result<Expr, JsError> {
        let left = self.parse_unary()?;
        if self.at_punct("**") {
            self.bump();
            let right = self.parse_exponent()?;
            return Ok(Expr::Binary {
                op: BinOp::Exp,
                left: Box::new(left),
                right: Box::new(right),
            });
        }
        Ok(left)
    }

    fn parse_unary(&mut self) -> Result<Expr, JsError> {
        if self.async_depth > 0 && self.at_ident("await") {
            self.bump();
            let operand = self.parse_unary()?;
            return Ok(Expr::Await(Box::new(operand)));
        }
        if self.generator_depth > 0 && self.at_ident("yield") {
            self.bump();
            if self.eat_punct("*") {
                let operand = self.parse_assignment()?;
                return Ok(Expr::YieldStar(Box::new(operand)));
            }
            if self.at_punct(";")
                || self.at_punct("}")
                || self.at_punct(")")
                || self.at_punct("]")
                || self.at_punct(",")
                || matches!(self.peek(), Tok::Eof)
            {
                return Ok(Expr::Yield(None));
            }
            let operand = self.parse_assignment()?;
            return Ok(Expr::Yield(Some(Box::new(operand))));
        }
        let prefix_update = if self.at_punct("++") {
            Some(UpdateOp::Increment)
        } else if self.at_punct("--") {
            Some(UpdateOp::Decrement)
        } else {
            None
        };
        if let Some(op) = prefix_update {
            self.bump();
            let target = self.parse_unary()?;
            if !matches!(target, Expr::Ident(_) | Expr::Member { .. }) {
                return self.err("invalid update target");
            }
            return Ok(Expr::Update {
                op,
                target: Box::new(target),
                prefix: true,
            });
        }
        if self.at_punct("!") {
            self.bump();
            return Ok(Expr::Unary {
                op: UnaryOp::Not,
                expr: Box::new(self.parse_unary()?),
                prefix: true,
            });
        }
        if self.at_punct("-") {
            self.bump();
            return Ok(Expr::Unary {
                op: UnaryOp::Neg,
                expr: Box::new(self.parse_unary()?),
                prefix: true,
            });
        }
        if self.at_punct("+") {
            self.bump();
            return Ok(Expr::Unary {
                op: UnaryOp::Plus,
                expr: Box::new(self.parse_unary()?),
                prefix: true,
            });
        }
        if self.at_punct("~") {
            self.bump();
            return Ok(Expr::Unary {
                op: UnaryOp::BitNot,
                expr: Box::new(self.parse_unary()?),
                prefix: true,
            });
        }
        if self.at_kw(Kw::Typeof) {
            self.bump();
            return Ok(Expr::Unary {
                op: UnaryOp::Typeof,
                expr: Box::new(self.parse_unary()?),
                prefix: true,
            });
        }
        if self.at_kw(Kw::Void) {
            self.bump();
            return Ok(Expr::Unary {
                op: UnaryOp::Void,
                expr: Box::new(self.parse_unary()?),
                prefix: true,
            });
        }
        if self.at_kw(Kw::Delete) {
            self.bump();
            return Ok(Expr::Unary {
                op: UnaryOp::Delete,
                expr: Box::new(self.parse_unary()?),
                prefix: true,
            });
        }
        if self.at_kw(Kw::New) {
            self.bump();
            let callee = self.parse_member_path()?;
            let args = if self.at_punct("(") {
                self.parse_args()?
            } else {
                Vec::new()
            };
            let call = Expr::Call {
                callee: Box::new(callee),
                args,
                new: true,
            };
            return self.parse_postfix_tail(call);
        }
        self.parse_postfix()
    }

    /// Member/call chain after a primary or `new` callee.
    fn parse_postfix(&mut self) -> Result<Expr, JsError> {
        let expr = self.parse_primary()?;
        self.parse_postfix_tail(expr)
    }

    fn parse_postfix_tail(&mut self, mut expr: Expr) -> Result<Expr, JsError> {
        loop {
            if self.at_punct("?.") {
                self.bump();
                if self.at_punct("[") {
                    self.bump();
                    let index = self.parse_expression()?;
                    self.expect_punct("]")?;
                    expr = Expr::OptionalMember {
                        object: Box::new(expr),
                        prop: MemberProp::Computed(Box::new(index)),
                    };
                } else if self.at_punct("(") {
                    let args = self.parse_args()?;
                    expr = Expr::OptionalCall {
                        callee: Box::new(expr),
                        args,
                    };
                } else {
                    let name = self.property_name()?;
                    expr = Expr::OptionalMember {
                        object: Box::new(expr),
                        prop: MemberProp::Named(name),
                    };
                }
            } else if self.at_punct(".") {
                self.bump();
                let name = self.property_name()?;
                expr = Expr::Member {
                    object: Box::new(expr),
                    prop: MemberProp::Named(name),
                };
            } else if self.at_punct("[") {
                self.bump();
                let index = self.parse_expression()?;
                self.expect_punct("]")?;
                expr = Expr::Member {
                    object: Box::new(expr),
                    prop: MemberProp::Computed(Box::new(index)),
                };
            } else if self.at_punct("(") {
                let args = self.parse_args()?;
                expr = Expr::Call {
                    callee: Box::new(expr),
                    args,
                    new: false,
                };
            } else {
                break;
            }
        }
        if self.at_punct("++") || self.at_punct("--") {
            let op = if self.at_punct("++") {
                UpdateOp::Increment
            } else {
                UpdateOp::Decrement
            };
            self.bump();
            if !matches!(
                expr,
                Expr::Ident(_) | Expr::Member { .. } | Expr::OptionalMember { .. }
            ) {
                return self.err("invalid update target");
            }
            return Ok(Expr::Update {
                op,
                target: Box::new(expr),
                prefix: false,
            });
        }
        Ok(expr)
    }

    /// A dotted/bracketed member path without calls (the `new` callee).
    fn parse_member_path(&mut self) -> Result<Expr, JsError> {
        let mut expr = self.parse_primary()?;
        loop {
            if self.at_punct(".") {
                self.bump();
                let name = self.property_name()?;
                expr = Expr::Member {
                    object: Box::new(expr),
                    prop: MemberProp::Named(name),
                };
            } else if self.at_punct("[") {
                self.bump();
                let index = self.parse_expression()?;
                self.expect_punct("]")?;
                expr = Expr::Member {
                    object: Box::new(expr),
                    prop: MemberProp::Computed(Box::new(index)),
                };
            } else {
                break;
            }
        }
        Ok(expr)
    }

    fn parse_args(&mut self) -> Result<Vec<Expr>, JsError> {
        self.expect_punct("(")?;
        let mut args = Vec::new();
        while !self.at_punct(")") {
            if self.eat_punct("...") {
                args.push(Expr::Spread(Box::new(self.parse_assignment()?)));
            } else {
                args.push(self.parse_assignment()?);
            }
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct(")")?;
        Ok(args)
    }

    /// Lookahead for a parenthesized arrow parameter list followed by `=>`.
    fn parse_arrow_body(&mut self, is_async: bool) -> Result<ArrowBody, JsError> {
        if is_async {
            self.async_depth += 1;
        }
        let body = if self.at_punct("{") {
            Ok(ArrowBody::Block(Arc::new(self.parse_block_body()?)))
        } else {
            Ok(ArrowBody::Expr(Box::new(self.parse_assignment()?)))
        };
        if is_async {
            self.async_depth = self.async_depth.saturating_sub(1);
        }
        body
    }

    fn parse_primary(&mut self) -> Result<Expr, JsError> {
        let tok = self.peek().clone();
        match tok {
            Tok::Num(n) => {
                self.bump();
                Ok(Expr::Lit(Lit::Num(n)))
            }
            Tok::BigInt(digits) => {
                self.bump();
                Ok(Expr::Lit(Lit::BigInt(digits)))
            }
            Tok::Str(s) => {
                self.bump();
                Ok(Expr::Lit(Lit::Str(s)))
            }
            Tok::Regex { pattern, flags } => {
                self.bump();
                Ok(Expr::Regex { pattern, flags })
            }
            Tok::Template(parts) => {
                self.bump();
                let mut segments = Vec::with_capacity(parts.len());
                for part in parts {
                    match part {
                        LexTemplatePart::Literal(text) => {
                            segments.push(TemplatePart::Str(text));
                        }
                        LexTemplatePart::Expr(source) => {
                            self.enter()?;
                            let parsed = tokenize_with_spans(&source).and_then(|spanned| {
                                let (tokens, spans): (Vec<Tok>, Vec<TokenSpan>) =
                                    spanned.into_iter().unzip();
                                let mut sub =
                                    Parser::new_with_spans(tokens, spans, self.max_depth);
                                sub.async_depth = self.async_depth;
                                sub.generator_depth = self.generator_depth;
                                let expr = sub.parse_expression()?;
                                if !matches!(sub.peek(), Tok::Eof) {
                                    return Err(sub.error_at_token(
                                        sub.pos,
                                        "unexpected token in template interpolation",
                                    ));
                                }
                                Ok(expr)
                            });
                            self.leave();
                            segments.push(TemplatePart::Expr(Box::new(parsed?)));
                        }
                    }
                }
                Ok(Expr::Template(segments))
            }
            Tok::Kw(Kw::True) => {
                self.bump();
                Ok(Expr::Lit(Lit::Bool(true)))
            }
            Tok::Kw(Kw::False) => {
                self.bump();
                Ok(Expr::Lit(Lit::Bool(false)))
            }
            Tok::Kw(Kw::Null) => {
                self.bump();
                Ok(Expr::Lit(Lit::Null))
            }
            Tok::Kw(Kw::This) => {
                self.bump();
                Ok(Expr::This)
            }
            Tok::Kw(Kw::Super) => {
                self.bump();
                Ok(Expr::Super)
            }
            Tok::Ident(name) => {
                if name == "import" && matches!(self.peek_at(1), Tok::Punct(p) if p == "(") {
                    self.bump();
                    self.expect_punct("(")?;
                    let specifier = self.parse_assignment()?;
                    self.expect_punct(")")?;
                    return Ok(Expr::DynamicImport(Box::new(specifier)));
                }
                if name == "async" {
                    // `async function` expression.
                    if matches!(self.peek_at(1), Tok::Kw(Kw::Function)) {
                        self.bump();
                        return self.parse_function_expr(true);
                    }
                    // `async x => ...`
                    if matches!(self.peek_at(1), Tok::Ident(_))
                        && matches!(self.peek_at(2), Tok::Punct(p) if p == "=>")
                    {
                        self.bump();
                        let param = self.expect_ident()?;
                        self.expect_punct("=>")?;
                        let body = self.parse_arrow_body(true)?;
                        return Ok(Expr::Arrow {
                            params: Arc::new(vec![Param::Name(param)]),
                            body,
                            is_async: true,
                        });
                    }
                    // `async (params) => ...`
                    if matches!(self.peek_at(1), Tok::Punct(p) if p == "(") {
                        let saved = self.pos;
                        let saved_depth = self.depth;
                        self.bump();
                        if let Ok(params) = self.parse_params() {
                            if self.eat_punct("=>") {
                                let body = self.parse_arrow_body(true)?;
                                return Ok(Expr::Arrow {
                                    params: Arc::new(params),
                                    body,
                                    is_async: true,
                                });
                            }
                        }
                        self.pos = saved;
                        self.depth = saved_depth;
                    }
                }
                self.bump();
                if self.eat_punct("=>") {
                    let body = self.parse_arrow_body(false)?;
                    return Ok(Expr::Arrow {
                        params: Arc::new(vec![Param::Name(name)]),
                        body,
                        is_async: false,
                    });
                }
                Ok(Expr::Ident(name))
            }
            Tok::Punct(p) if p == "(" => {
                let saved = self.pos;
                let saved_depth = self.depth;
                if let Ok(params) = self.parse_params() {
                    if self.eat_punct("=>") {
                        let body = self.parse_arrow_body(false)?;
                        return Ok(Expr::Arrow {
                            params: Arc::new(params),
                            body,
                            is_async: false,
                        });
                    }
                }
                self.pos = saved;
                self.depth = saved_depth;
                self.bump();
                if self.at_punct("{") {
                    let object = self.parse_object()?;
                    // Parenthesized object destructuring assignment
                    // `({ a, b } = value)` (job 00000892).
                    if self.at_punct("=") {
                        self.bump();
                        let value = self.parse_assignment()?;
                        self.expect_punct(")")?;
                        return Ok(Expr::Assign {
                            op: AssignOp::Set,
                            target: Box::new(object),
                            value: Box::new(value),
                        });
                    }
                    self.expect_punct(")")?;
                    return Ok(object);
                }
                let expr = self.parse_expression()?;
                self.expect_punct(")")?;
                Ok(expr)
            }
            Tok::Punct(p) if p == "[" => self.parse_array(),
            Tok::Punct(p) if p == "{" => self.parse_object(),
            Tok::Kw(Kw::Function) => self.parse_function_expr(false),
            Tok::Kw(Kw::Class) => self.parse_class_expr(),
            other => self.err(format!("unexpected token {other:?}")),
        }
    }

    fn parse_array(&mut self) -> Result<Expr, JsError> {
        self.expect_punct("[")?;
        let mut items = Vec::new();
        while !self.at_punct("]") {
            if self.eat_punct("...") {
                items.push(Expr::Spread(Box::new(self.parse_assignment()?)));
                if !self.eat_punct(",") {
                    break;
                }
                continue;
            }
            if self.eat_punct(",") {
                items.push(Expr::Lit(Lit::Null));
                continue;
            }
            items.push(self.parse_assignment()?);
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct("]")?;
        Ok(Expr::Array(items))
    }

    fn parse_object(&mut self) -> Result<Expr, JsError> {
        self.expect_punct("{")?;
        let mut entries = Vec::new();
        while !self.at_punct("}") {
            if self.eat_punct("...") {
                entries.push(ObjectEntry::Spread(self.parse_assignment()?));
                if !self.eat_punct(",") {
                    break;
                }
                continue;
            }
            // Computed property name: `{ [expr]: value }` or `{ [expr]() {} }`.
            if self.at_punct("[") {
                self.bump();
                let key_expr = self.parse_assignment()?;
                self.expect_punct("]")?;
                if self.at_punct("(") {
                    let params = self.parse_params()?;
                    let body = self.parse_block_body()?;
                    entries.push(ObjectEntry::ComputedMethod(
                        key_expr,
                        Expr::Function {
                            name: None,
                            params: Arc::new(params),
                            body: Arc::new(body),
                            is_async: false,
                            generator: false,
                        },
                    ));
                } else {
                    self.expect_punct(":")?;
                    let value = self.parse_assignment()?;
                    entries.push(ObjectEntry::ComputedProperty(key_expr, value));
                }
                if !self.eat_punct(",") {
                    break;
                }
                continue;
            }
            // Async or generator method shorthand: `{ async foo() {} }`,
            // `{ *foo() {} }`, `{ async *foo() {} }` (job 00000071).
            let async_method = self.at_ident("async")
                && (matches!(self.peek_at(1), Tok::Punct(p) if p == "*")
                    || (matches!(
                        self.peek_at(1),
                        Tok::Ident(_) | Tok::Kw(_) | Tok::Str(_) | Tok::Num(_)
                    ) && matches!(self.peek_at(2), Tok::Punct(p) if p == "(")));
            if async_method || self.at_punct("*") {
                if async_method {
                    self.bump();
                }
                let generator = self.eat_punct("*");
                let key = self.property_name()?;
                let params = self.parse_params()?;
                let body = self.parse_function_body(async_method, generator)?;
                entries.push(ObjectEntry::Property(
                    key,
                    Expr::Function {
                        name: None,
                        params: Arc::new(params),
                        body: Arc::new(body),
                        is_async: async_method,
                        generator,
                    },
                ));
                if !self.eat_punct(",") {
                    break;
                }
                continue;
            }
            // `get name() {}` / `set name(v) {}`: the accessor keyword is only
            // an accessor when a property name and `(` follow (so `{ get: 1 }`
            // and a method named `get` still parse as ordinary members).
            let accessor = match self.peek() {
                Tok::Ident(word) if word == "get" || word == "set" => {
                    matches!(self.peek_at(1), Tok::Punct(p) if p == "[")
                        || (matches!(
                            self.peek_at(1),
                            Tok::Ident(_) | Tok::Kw(_) | Tok::Str(_) | Tok::Num(_)
                        ) && matches!(self.peek_at(2), Tok::Punct(p) if p == "("))
                }
                _ => false,
            };
            if accessor {
                let word = match self.bump() {
                    Tok::Ident(word) => word,
                    _ => unreachable!(),
                };
                let mut computed = false;
                let mut key_expr = None;
                let key = if self.at_punct("[") {
                    self.bump();
                    computed = true;
                    key_expr = Some(self.parse_assignment()?);
                    self.expect_punct("]")?;
                    String::new()
                } else {
                    self.property_name()?
                };
                let params = self.parse_params()?;
                let body = self.parse_block_body()?;
                let function = Expr::Function {
                    name: None,
                    params: Arc::new(params),
                    body: Arc::new(body),
                    is_async: false,
                    generator: false,
                };
                if computed {
                    let key = key_expr.unwrap();
                    entries.push(if word == "get" {
                        ObjectEntry::ComputedGetter(key, function)
                    } else {
                        ObjectEntry::ComputedSetter(key, function)
                    });
                } else {
                    entries.push(if word == "get" {
                        ObjectEntry::Getter(key, function)
                    } else {
                        ObjectEntry::Setter(key, function)
                    });
                }
                if !self.eat_punct(",") {
                    break;
                }
                continue;
            }
            let key = self.property_name()?;
            if self.at_punct("(") {
                // Method shorthand `{ foo(a) { ... } }`.
                let params = self.parse_params()?;
                let body = self.parse_block_body()?;
                entries.push(ObjectEntry::Property(
                    key,
                    Expr::Function {
                        name: None,
                        params: Arc::new(params),
                        body: Arc::new(body),
                        is_async: false,
                        generator: false,
                    },
                ));
            } else if self.eat_punct(":") {
                let value = self.parse_assignment()?;
                entries.push(ObjectEntry::Property(key, value));
            } else {
                // Shorthand `{ answer }` is the name reference.
                entries.push(ObjectEntry::Property(key.clone(), Expr::Ident(key)));
            }
            if !self.eat_punct(",") {
                break;
            }
        }
        self.expect_punct("}")?;
        Ok(Expr::Object(entries))
    }
}

fn collect_pattern_names(pattern: &Pattern, out: &mut Vec<String>) {
    match pattern {
        Pattern::Ident(name) => out.push(name.clone()),
        Pattern::Hole => {}
        Pattern::Rest(inner) | Pattern::Default(inner, _) => collect_pattern_names(inner, out),
        Pattern::Array(items) => {
            for item in items {
                collect_pattern_names(item, out);
            }
        }
        Pattern::Object(entries) => {
            for (_, pat) in entries {
                collect_pattern_names(pat, out);
            }
        }
    }
}

fn number_to_key(n: f64) -> String {
    if n.fract() == 0.0 && n.is_finite() {
        format!("{}", n as i64)
    } else {
        format!("{n}")
    }
}

/// Parse source into a program under the default resource bounds.
pub fn parse(source: &str) -> Result<Program, JsError> {
    parse_with_options(source, &ParseOptions::default())
}

/// Parse source with explicit resource bounds.
pub fn parse_with_options(source: &str, options: &ParseOptions) -> Result<Program, JsError> {
    if source.len() > options.max_source_bytes {
        return Err(JsError::new(format!(
            "parse error: source is {} bytes, limit {} bytes (raise the script budget or split the bundle)",
            source.len(),
            options.max_source_bytes
        )));
    }
    let spanned = tokenize_with_spans(source)?;
    if spanned.len() > options.max_tokens {
        return Err(JsError::new(format!(
            "parse error: {} tokens, limit {} tokens (raise the script budget or split the bundle)",
            spanned.len(),
            options.max_tokens
        )));
    }
    let (tokens, spans): (Vec<Tok>, Vec<TokenSpan>) = spanned.into_iter().unzip();
    let mut parser = Parser::new_with_spans(tokens, spans, options.max_depth);
    parser.parse_program()
}
