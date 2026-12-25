//! A small ES module loader for `jawn-web` (A4.1).
//!
//! Static `import`/`export` declarations are lowered to a module registry on
//! `globalThis.__jawn_modules` and evaluated in dependency order. Dependencies
//! resolve and fetch through the same `Network` + `ScriptPolicy` as classic
//! scripts; cycles, depth/size limits and unsupported syntax are reported as
//! contained failures rather than aborting the page. Dynamic `import()` is
//! lowered to a preloaded promise (`__jawn_import`); specifiers must be string
//! literals so the graph can fetch them under policy, and a runtime specifier
//! returns a rejected promise. Exports are live getters and imported bindings
//! read through the module registry on every use, so a module's later
//! reassignment is visible to its importers.

use std::collections::{HashMap, HashSet};

use crate::net::{resolve_url, Credentials, RequestInit, RequestMode};
use crate::policy::ScriptPolicy;
use crate::runtime::JsRuntime;
use crate::Page;

pub const MODULE_REGISTRY_GLOBAL: &str = "__jawn_modules";
const MAX_MODULES: usize = 64;
const MAX_DEPTH: usize = 16;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ModuleFailure {
    pub source: String,
    pub message: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ModuleReport {
    pub evaluated: usize,
    pub failures: Vec<ModuleFailure>,
}

/// The lowered form of one module: its dependency specifiers and the body that
/// evaluates inside the module factory (with exports prelude appended).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TransformedModule {
    pub deps: Vec<String>,
    pub body: String,
}

/// Lower a single module's top-level static imports and exports.
pub fn transform_module(code: &str) -> Result<TransformedModule, String> {
    let mut deps = Vec::new();
    let mut out = String::new();
    let mut bindings: Vec<(String, String)> = Vec::new();
    let lines: Vec<&str> = code.lines().collect();
    let mut index = 0usize;
    while index < lines.len() {
        let raw = lines[index];
        let trimmed = raw.trim_start();
        if starts_statement(trimmed, "import") {
            let mut stmt = trimmed.to_string();
            index += 1;
            while needs_more(&stmt) && index < lines.len() {
                stmt.push(' ');
                stmt.push_str(lines[index].trim());
                index += 1;
            }
            let lowered = lower_import(&stmt)?;
            if let Some(dep) = lowered.dep {
                deps.push(dep);
            }
            bindings.extend(lowered.bindings);
            for line in lowered.lines {
                out.push_str(&line);
                out.push('\n');
            }
            continue;
        }
        if starts_statement(trimmed, "export") {
            let mut stmt = trimmed.to_string();
            index += 1;
            // `export default function/class` may span lines; collect until a
            // balanced brace or a semicolon for simple declarations.
            while needs_more_export(&stmt) && index < lines.len() {
                stmt.push('\n');
                stmt.push_str(lines[index]);
                index += 1;
            }
            let lowered = lower_export(&stmt, &bindings)?;
            if let Some(dep) = lowered.dep {
                deps.push(dep);
            }
            for line in lowered.lines {
                out.push_str(&line);
                out.push('\n');
            }
            continue;
        }
        out.push_str(&rewrite_bindings(raw, &bindings));
        out.push('\n');
        index += 1;
    }
    let (rewritten, dynamic_deps) = lower_dynamic_imports(&out);
    out = rewritten;
    deps.extend(dynamic_deps);
    Ok(TransformedModule {
        deps,
        body: out,
    })
}

/// Lower `import("literal")` calls to `__jawn_import("literal")` and collect
/// the literal specifiers as graph dependencies. Strings and comments are
/// copied untouched; a non-literal call is still lowered and rejected by the
/// module prelude at runtime.
fn lower_dynamic_imports(source: &str) -> (String, Vec<String>) {
    let bytes = source.as_bytes();
    let mut out = String::with_capacity(source.len());
    let mut deps = Vec::new();
    let mut i = 0usize;
    while i < bytes.len() {
        let b = bytes[i];
        if b == b'/' && bytes.get(i + 1) == Some(&b'/') {
            let start = i;
            while i < bytes.len() && bytes[i] != b'\n' {
                i += 1;
            }
            out.push_str(&source[start..i]);
            continue;
        }
        if b == b'/' && bytes.get(i + 1) == Some(&b'*') {
            let start = i;
            i += 2;
            while i + 1 < bytes.len() && !(bytes[i] == b'*' && bytes[i + 1] == b'/') {
                i += 1;
            }
            i = (i + 2).min(bytes.len());
            out.push_str(&source[start..i]);
            continue;
        }
        if b == b'\'' || b == b'"' || b == b'`' {
            let start = i;
            let quote = b;
            i += 1;
            while i < bytes.len() {
                if bytes[i] == b'\\' {
                    i += 2;
                    continue;
                }
                if bytes[i] == quote {
                    i += 1;
                    break;
                }
                i += 1;
            }
            i = i.min(bytes.len());
            out.push_str(&source[start..i]);
            continue;
        }
        if b == b'i' && source[i..].starts_with("import") {
            let prev = if i == 0 {
                None
            } else {
                source[..i].chars().last()
            };
            let next = source[i + 6..].chars().next();
            let is_boundary = |ch: Option<char>| match ch {
                None => true,
                Some(ch) => !(ch.is_alphanumeric() || ch == '_' || ch == '$' || ch == '.'),
            };
            if is_boundary(prev) && is_boundary(next) {
                let mut k = i + 6;
                while k < bytes.len() && bytes[k].is_ascii_whitespace() {
                    k += 1;
                }
                if bytes.get(k) == Some(&b'(') {
                    let mut m = k + 1;
                    while m < bytes.len() && bytes[m].is_ascii_whitespace() {
                        m += 1;
                    }
                    let quote = bytes.get(m).copied();
                    if quote == Some(b'\'') || quote == Some(b'"') {
                        let quote = quote.unwrap();
                        let mut p = m + 1;
                        let mut spec = String::new();
                        let mut closed = false;
                        while p < bytes.len() {
                            let c = bytes[p];
                            if c == b'\\' && p + 1 < bytes.len() {
                                let esc = bytes[p + 1];
                                spec.push(match esc {
                                    b'n' => '\n',
                                    b'r' => '\r',
                                    b't' => '\t',
                                    b'0' => '\0',
                                    other => other as char,
                                });
                                p += 2;
                                continue;
                            }
                            if c == quote {
                                closed = true;
                                p += 1;
                                break;
                            }
                            if c == b'\n' {
                                break;
                            }
                            let ch = source[p..].chars().next().unwrap();
                            spec.push(ch);
                            p += ch.len_utf8();
                        }
                        if closed {
                            let mut q = p;
                            while q < bytes.len() && bytes[q].is_ascii_whitespace() {
                                q += 1;
                            }
                            if bytes.get(q) == Some(&b')') {
                                deps.push(spec.clone());
                                out.push_str("__jawn_import(");
                                out.push_str(&js_string(&spec));
                                out.push(')');
                                i = q + 1;
                                continue;
                            }
                        }
                    }
                    out.push_str("__jawn_import(");
                    i = k + 1;
                    continue;
                }
            }
        }
        let ch = source[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    (out, deps)
}

/// The dependency specifiers a module statically imports (including re-exports).
pub fn static_imports(code: &str) -> Result<Vec<String>, String> {
    Ok(transform_module(code)?.deps)
}

fn starts_statement(line: &str, keyword: &str) -> bool {
    let Some(rest) = line.strip_prefix(keyword) else {
        return false;
    };
    if rest.is_empty() {
        return true;
    }
    let next = rest.chars().next().unwrap_or(' ');
    next.is_whitespace() || next == '{' || next == '*' || next == '"' || next == '\''
}

fn needs_more(stmt: &str) -> bool {
    let trimmed = stmt.trim();
    if trimmed.ends_with(';') {
        return false;
    }
    // A bare `import "x"` without a semicolon is complete when quoted.
    if trimmed.starts_with("import") && !trimmed.contains("from") {
        return !has_closed_quote(trimmed);
    }
    !has_closed_quote(trimmed) || !trimmed.contains(" from ")
}

fn needs_more_export(stmt: &str) -> bool {
    let trimmed = stmt.trim();
    if trimmed.ends_with(';') || trimmed.ends_with('}') {
        return false;
    }
    let opens = trimmed.matches('{').count();
    let closes = trimmed.matches('}').count();
    opens > closes
}

fn has_closed_quote(text: &str) -> bool {
    let mut quote: Option<char> = None;
    for ch in text.chars() {
        match quote {
            Some(q) if ch == q => quote = None,
            Some(_) => {}
            None if ch == '"' || ch == '\'' => quote = Some(ch),
            None => {}
        }
    }
    quote.is_none()
}

fn quoted_after(stmt: &str, from: usize) -> Option<String> {
    let rest = &stmt[from..];
    let start = rest.find(['"', '\''])?;
    let quote = rest[start..].chars().next()?;
    let tail = &rest[start + 1..];
    let end = tail.find(quote)?;
    Some(tail[..end].to_string())
}

fn find_from(stmt: &str) -> Option<usize> {
    let bytes = stmt.as_bytes();
    let mut quote: Option<u8> = None;
    let mut depth = 0i32;
    let mut index = 0usize;
    while index < bytes.len() {
        let byte = bytes[index];
        match quote {
            Some(q) if byte == q => quote = None,
            Some(_) => {}
            None if byte == b'"' || byte == b'\'' => quote = Some(byte),
            None if byte == b'{' || byte == b'(' || byte == b'[' => depth += 1,
            None if byte == b'}' || byte == b')' || byte == b']' => depth -= 1,
            None if depth == 0
                && stmt[index..].starts_with("from")
                && (index == 0 || !is_ident_byte(bytes[index - 1]))
                && (index + 4 >= bytes.len() || !is_ident_byte(bytes[index + 4])) =>
            {
                return Some(index);
            }
            None => {}
        }
        index += 1;
    }
    None
}

fn is_ident_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || byte == b'_' || byte == b'$'
}

fn is_ident(text: &str) -> bool {
    let mut chars = text.chars();
    let Some(first) = chars.next() else {
        return false;
    };
    (first.is_ascii_alphabetic() || first == '_' || first == '$')
        && chars.all(|ch| ch.is_ascii_alphanumeric() || ch == '_' || ch == '$')
}

struct Lowered {
    dep: Option<String>,
    lines: Vec<String>,
    bindings: Vec<(String, String)>,
}

fn lower_import(stmt: &str) -> Result<Lowered, String> {
    let trimmed = stmt.trim().trim_end_matches(';').trim();
    let after_keyword = trimmed["import".len()..].trim();
    if after_keyword.starts_with('"') || after_keyword.starts_with('\'') {
        let dep = quoted_after(trimmed, "import".len())
            .ok_or_else(|| format!("import without a quoted module specifier: {trimmed}"))?;
        return Ok(Lowered {
            dep: Some(dep),
            lines: Vec::new(),
            bindings: Vec::new(),
        });
    }
    let Some(from) = find_from(trimmed) else {
        return Err(format!("unsupported import statement: {trimmed}"));
    };
    let dep = quoted_after(trimmed, from).ok_or_else(|| {
        format!("import without a quoted module specifier: {trimmed}")
    })?;
    let clause = trimmed["import".len()..from].trim();
    let mut lines = Vec::new();
    let mut bindings = Vec::new();
    if clause.is_empty() {
        return Ok(Lowered {
            dep: Some(dep),
            lines,
            bindings,
        });
    }
    let spec = js_string(&dep);
    let mut rest = clause;
    if let Some(star) = rest.find('*') {
        let after = rest[star + 1..].trim();
        let name = after
            .strip_prefix("as")
            .map(str::trim)
            .filter(|name| is_ident(name))
            .ok_or_else(|| format!("unsupported namespace import: {trimmed}"))?;
        lines.push(format!("var {name} = __jawn_module({spec});"));
        rest = rest[..star].trim().trim_end_matches(',').trim();
    }
    if let Some(brace) = rest.find('{') {
        let close = rest.rfind('}').ok_or_else(|| {
            format!("unterminated named import: {trimmed}")
        })?;
        let default_part = rest[..brace].trim().trim_end_matches(',').trim();
        if !default_part.is_empty() {
            if !is_ident(default_part) {
                return Err(format!("unsupported default import: {trimmed}"));
            }
            bindings.push((
                default_part.to_string(),
                format!("__jawn_module({spec}).default"),
            ));
        }
        let named = &rest[brace + 1..close];
        for (local, exported) in named_import_bindings(named, &trimmed)? {
            bindings.push((local, format!("__jawn_module({spec}).{exported}")));
        }
    } else {
        let clause = rest.trim();
        if !clause.is_empty() {
            if !is_ident(clause) {
                return Err(format!("unsupported default import: {trimmed}"));
            }
            bindings.push((
                clause.to_string(),
                format!("__jawn_module({spec}).default"),
            ));
        }
    }
    Ok(Lowered {
        dep: Some(dep),
        lines,
        bindings,
    })
}

fn named_import_bindings(named: &str, stmt: &str) -> Result<Vec<(String, String)>, String> {
    let mut pairs = Vec::new();
    for item in named.split(',') {
        let item = item.trim();
        if item.is_empty() {
            continue;
        }
        let mut words = item.split_whitespace();
        let exported = words.next().unwrap_or("");
        if !is_ident(exported) {
            return Err(format!("unsupported named import {item:?} in {stmt}"));
        }
        let local = match words.next() {
            None => exported.to_string(),
            Some("as") => {
                let alias = words.next().unwrap_or("");
                if !is_ident(alias) || words.next().is_some() {
                    return Err(format!("unsupported named import {item:?} in {stmt}"));
                }
                alias.to_string()
            }
            Some(_) => return Err(format!("unsupported named import {item:?} in {stmt}")),
        };
        pairs.push((local, exported.to_string()));
    }
    Ok(pairs)
}

fn getter_line(exported: &str, expression: &str) -> String {
    format!(
        "Object.defineProperty(__exports, {}, {{ enumerable: true, configurable: true, get: function () {{ return {}; }} }});",
        js_string(exported),
        expression
    )
}

fn export_bindings(
    named: &str,
    target: Option<&str>,
    stmt: &str,
    bindings: &[(String, String)],
) -> Result<Vec<String>, String> {
    let mut lines = Vec::new();
    let source = target.map(|dep| format!("__jawn_module({})", js_string(dep)));
    for item in named.split(',') {
        let item = item.trim();
        if item.is_empty() {
            continue;
        }
        let mut words = item.split_whitespace();
        let local = words.next().unwrap_or("");
        if !is_ident(local) {
            return Err(format!("unsupported export {item:?} in {stmt}"));
        }
        let exported = match words.next() {
            None => local.to_string(),
            Some("as") => {
                let alias = words.next().unwrap_or("");
                if !is_ident(alias) || words.next().is_some() {
                    return Err(format!("unsupported export {item:?} in {stmt}"));
                }
                alias.to_string()
            }
            Some(_) => return Err(format!("unsupported export {item:?} in {stmt}")),
        };
        let expression = match &source {
            Some(source) => format!("{source}.{local}"),
            None => rewrite_bindings(local, bindings),
        };
        lines.push(getter_line(&exported, &expression));
    }
    Ok(lines)
}

fn lower_export(stmt: &str, bindings: &[(String, String)]) -> Result<Lowered, String> {
    let trimmed = stmt.trim();
    let rest = trimmed["export".len()..].trim();
    let mut lines = Vec::new();
    let mut dep = None;

    if let Some(after) = rest.strip_prefix('*') {
        let after = after.trim();
        // `export * as ns from "m"` re-exports the whole namespace object;
        // bare `export * from "m"` forwards every non-default export as a
        // live getter.
        let (namespace, tail) = match after.strip_prefix("as") {
            Some(after_as)
                if after_as
                    .chars()
                    .next()
                    .map_or(false, char::is_whitespace) =>
            {
                let rest_after_as = after_as.trim_start();
                let name = rest_after_as.split_whitespace().next().unwrap_or("");
                if !is_ident(name) {
                    return Err(format!(
                        "unsupported namespace re-export namespace: {trimmed}"
                    ));
                }
                (
                    Some(name.to_string()),
                    rest_after_as[name.len()..].trim_start(),
                )
            }
            _ => (None, after),
        };
        let dep_spec = tail
            .strip_prefix("from")
            .map(str::trim)
            .and_then(|after_from| quoted_after(after_from, 0))
            .ok_or_else(|| format!("unsupported star re-export: {trimmed}"))?;
        match namespace {
            Some(name) => lines.push(getter_line(
                &name,
                &format!("__jawn_module({})", js_string(&dep_spec)),
            )),
            None => lines.push(format!(
                "(function (src) {{ var keys = Object.keys(src); for (var i = 0; i < keys.length; i++) {{ var key = keys[i]; if (key === \"default\") {{ continue; }} Object.defineProperty(__exports, key, {{ enumerable: true, configurable: true, get: (function (name) {{ return function () {{ return src[name]; }}; }})(key) }}); }} }})(__jawn_module({}));",
                js_string(&dep_spec)
            )),
        }
        return Ok(Lowered {
            dep: Some(dep_spec),
            lines,
            bindings: Vec::new(),
        });
    }

    if rest.starts_with('{') {
        let close = rest.find('}').ok_or_else(|| {
            format!("unterminated export list: {trimmed}")
        })?;
        let named = &rest[1..close];
        let tail = rest[close + 1..].trim().trim_end_matches(';').trim();
        let target = if tail.is_empty() {
            None
        } else if let Some(from_tail) = tail.strip_prefix("from") {
            let spec = quoted_after(from_tail.trim(), 0)
                .ok_or_else(|| format!("re-export without specifier: {trimmed}"))?;
            dep = Some(spec.clone());
            Some(spec)
        } else {
            return Err(format!("unsupported export tail in {trimmed}"));
        };
        lines.extend(export_bindings(named, target.as_deref(), trimmed, bindings)?);
        return Ok(Lowered {
            dep,
            lines,
            bindings: Vec::new(),
        });
    }

    if let Some(default_expr) = rest.strip_prefix("default") {
        let expr = default_expr.trim_start();
        if expr.trim().is_empty() || expr.trim() == ";" {
            return Err(format!("empty export default in {trimmed}"));
        }
        let clean = expr.trim().trim_end_matches(';').trim();
        if is_ident(clean) {
            lines.push(getter_line("default", &rewrite_bindings(clean, bindings)));
        } else {
            let rewritten = rewrite_bindings(expr, bindings);
            lines.push(format!("__exports.default = {rewritten}"));
            if !rewritten.trim_end().ends_with(';') {
                lines.push(";".to_string());
            }
        }
        return Ok(Lowered {
            dep,
            lines,
            bindings: Vec::new(),
        });
    }

    for keyword in ["const", "let", "var"] {
        if let Some(after) = rest.strip_prefix(keyword) {
            if after.chars().next().map_or(false, char::is_whitespace) {
                let decl = after.trim_start();
                let names = declared_names(decl)?;
                lines.push(rewrite_bindings(&format!("{keyword} {decl}"), bindings));
                for name in &names {
                    lines.push(getter_line(name, name));
                }
                return Ok(Lowered {
                    dep,
                    lines,
                    bindings: Vec::new(),
                });
            }
        }
    }

    for keyword in ["async function", "function", "class"] {
        if let Some(after) = rest.strip_prefix(keyword) {
            if after.chars().next().map_or(false, char::is_whitespace) || after.starts_with('(') {
                let decl = after.trim_start();
                let name = decl
                    .split(['(', ' ', '{', '\n'])
                    .next()
                    .unwrap_or("");
                if !is_ident(name) {
                    return Err(format!("unsupported exported {keyword}: {trimmed}"));
                }
                lines.push(rewrite_bindings(&format!("{keyword} {decl}"), bindings));
                lines.push(getter_line(name, name));
                return Ok(Lowered {
                    dep,
                    lines,
                    bindings: Vec::new(),
                });
            }
        }
    }

    Err(format!("unsupported export statement: {trimmed}"))
}

fn next_significant(code: &str, from: usize) -> Option<char> {
    code[from..].chars().find(|ch| !ch.is_whitespace())
}

/// The bound names of an exported `const`/`let`/`var` declaration:
/// `a = 1, b = 2` yields `["a", "b"]`; commas inside strings, parens, braces
/// or brackets do not split declarators, and a destructuring pattern is
/// refused as unsupported rather than lowered wrongly.
fn declared_names(decl: &str) -> Result<Vec<String>, String> {
    let mut names = Vec::new();
    for part in split_top_level_commas(decl) {
        let part = part.trim().trim_end_matches(';').trim();
        if part.is_empty() {
            continue;
        }
        let head = part.split('=').next().unwrap_or("").trim();
        if !is_ident(head) {
            return Err(format!(
                "unsupported exported declaration name: {part}"
            ));
        }
        names.push(head.to_string());
    }
    if names.is_empty() {
        return Err(format!("unsupported exported declaration: {decl}"));
    }
    Ok(names)
}

fn split_top_level_commas(text: &str) -> Vec<&str> {
    let bytes = text.as_bytes();
    let mut parts = Vec::new();
    let mut depth = 0i32;
    let mut quote: Option<u8> = None;
    let mut start = 0usize;
    let mut index = 0usize;
    while index < bytes.len() {
        let byte = bytes[index];
        if let Some(active) = quote {
            if byte == b'\\' {
                index += 2;
                continue;
            }
            if byte == active {
                quote = None;
            }
            index += 1;
            continue;
        }
        match byte {
            b'"' | b'\'' | b'`' => quote = Some(byte),
            b'(' | b'[' | b'{' => depth += 1,
            b')' | b']' | b'}' => depth -= 1,
            b',' if depth <= 0 => {
                parts.push(&text[start..index]);
                start = index + 1;
            }
            _ => {}
        }
        index += 1;
    }
    parts.push(&text[start..]);
    parts
}

fn is_declaration_name(word: &str) -> bool {
    matches!(word, "function" | "var" | "let" | "const" | "class")
}

fn rewrite_bindings(code: &str, bindings: &[(String, String)]) -> String {
    if bindings.is_empty() {
        return code.to_string();
    }
    let bytes = code.as_bytes();
    let mut out = String::with_capacity(code.len());
    let mut index = 0usize;
    let mut last_significant = '\0';
    let mut last_word = String::new();
    while index < bytes.len() {
        let byte = bytes[index];
        if byte == b'/' && bytes.get(index + 1) == Some(&b'/') {
            let start = index;
            while index < bytes.len() && bytes[index] != b'\n' {
                index += 1;
            }
            out.push_str(&code[start..index]);
            continue;
        }
        if byte == b'/' && bytes.get(index + 1) == Some(&b'*') {
            let start = index;
            index += 2;
            while index + 1 < bytes.len()
                && !(bytes[index] == b'*' && bytes[index + 1] == b'/')
            {
                index += 1;
            }
            index = (index + 2).min(bytes.len());
            out.push_str(&code[start..index]);
            continue;
        }
        if byte == b'"' || byte == b'\'' || byte == b'`' {
            let start = index;
            let quote = byte;
            index += 1;
            while index < bytes.len() {
                if bytes[index] == b'\\' {
                    index += 2;
                    continue;
                }
                if bytes[index] == quote {
                    index += 1;
                    break;
                }
                index += 1;
            }
            index = index.min(bytes.len());
            out.push_str(&code[start..index]);
            continue;
        }
        if byte.is_ascii_alphabetic() || byte == b'_' || byte == b'$' {
            let start = index;
            index += 1;
            while index < bytes.len() && is_ident_byte(bytes[index]) {
                index += 1;
            }
            let word = &code[start..index];
            let mut replacement = None;
            if let Some((_, expression)) = bindings.iter().find(|(local, _)| local == word) {
                let previous = last_significant;
                let next = next_significant(code, index);
                if previous != '.' && !is_declaration_name(&last_word) {
                    if next == Some(':') && (previous == '{' || previous == ',') {
                        // Object literal property key stays as written.
                    } else if (previous == '{' || previous == ',')
                        && (next == Some('}') || next == Some(','))
                    {
                        // Shorthand property: keep the key and expand the value.
                        replacement = Some(format!("{word}: {expression}"));
                    } else {
                        replacement = Some(expression.clone());
                    }
                }
            }
            match replacement {
                Some(text) => out.push_str(&text),
                None => out.push_str(word),
            }
            last_word.clear();
            last_word.push_str(word);
            last_significant = word.chars().last().unwrap_or('\0');
            continue;
        }
        let ch = code[index..].chars().next().unwrap();
        out.push(ch);
        index += ch.len_utf8();
        if !ch.is_whitespace() {
            last_significant = ch;
            last_word.clear();
        }
    }
    out
}

fn js_string(value: &str) -> String {
    let mut out = String::from("\"");
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            ch => out.push(ch),
        }
    }
    out.push('"');
    out
}

fn module_prelude(id: &str, resolved_deps: &[(String, String)]) -> String {
    let mut map = String::new();
    for (spec, resolved) in resolved_deps {
        map.push_str(&js_string(spec));
        map.push(':');
        map.push_str(&js_string(resolved));
        map.push(',');
    }
    format!(
        "(function () {{\nvar __exports = (globalThis.{MODULE_REGISTRY_GLOBAL} = globalThis.{MODULE_REGISTRY_GLOBAL} || {{}})[{id}] = (globalThis.{MODULE_REGISTRY_GLOBAL}[{id}] || {{}});\nvar __JAWN_DEPS__ = {{{map}}};\nfunction __jawn_module(id) {{ return globalThis.{MODULE_REGISTRY_GLOBAL}[__JAWN_DEPS__[id] || id] || {{}}; }}\nfunction __jawn_import(spec) {{ var id = __JAWN_DEPS__[String(spec)]; if (!id) {{ return Promise.reject(new Error(\"dynamic import specifier is not preloaded: \" + String(spec))); }} return Promise.resolve(__jawn_module(id)); }}\n",
        id = js_string(id)
    )
}

fn module_source(
    id: &str,
    body: &str,
    resolved_deps: &[(String, String)],
) -> String {
    format!(
        "{}{}\n}})();\n",
        module_prelude(id, resolved_deps),
        body
    )
}

struct Graph<'a> {
    page: &'a Page,
    page_url: &'a str,
    policy: &'a ScriptPolicy,
    now: u64,
    runtime: &'a mut dyn JsRuntime,
    loaded: HashMap<String, ()>,
    visiting: HashSet<String>,
    report: ModuleReport,
}

impl<'a> Graph<'a> {
    fn visit(
        &mut self,
        id: &str,
        base_url: &str,
        code: Option<&str>,
        depth: usize,
    ) -> Result<(), String> {
        if self.loaded.contains_key(id) {
            return Ok(());
        }
        if self.visiting.contains(id) {
            return Err(format!("module cycle detected at {id}"));
        }
        if depth > MAX_DEPTH {
            return Err(format!("module graph exceeds depth {MAX_DEPTH} at {id}"));
        }
        if self.loaded.len() >= MAX_MODULES {
            return Err(format!("module graph exceeds {MAX_MODULES} modules at {id}"));
        }
        self.visiting.insert(id.to_string());
        let code = match code {
            Some(code) => code.to_string(),
            None => self.fetch_module(id)?,
        };
        let transformed = transform_module(&code)?;
        let mut resolved_deps = Vec::new();
        for dep in &transformed.deps {
            let resolved = resolve_url(base_url, dep)
                .ok_or_else(|| format!("invalid module specifier {dep:?} in {id}"))?;
            if !self.policy.allows_module(self.page_url, &resolved) {
                return Err(format!(
                    "module origin {resolved} is not allowed for {}",
                    self.page_url
                ));
            }
            resolved_deps.push((dep.clone(), resolved.clone()));
            let dep_id = resolved.clone();
            self.visit(&dep_id, &resolved, None, depth + 1)?;
        }
        let script = module_source(id, &transformed.body, &resolved_deps);
        self.runtime
            .eval(&script)
            .and_then(|_| self.runtime.drain_jobs())
            .map_err(|error| error.message)?;
        self.visiting.remove(id);
        self.loaded.insert(id.to_string(), ());
        self.report.evaluated += 1;
        Ok(())
    }

    fn fetch_module(&mut self, url: &str) -> Result<String, String> {
        if !self.policy.allow_external {
            return Err(format!("external modules are refused: {url}"));
        }
        let mut init = RequestInit::default();
        init.credentials = Credentials::SameOrigin;
        init.mode = RequestMode::NoCors;
        let response = self
            .page
            .network
            .fetch(self.page_url, url, &init, &self.page.cookies, self.now)
            .map_err(|error| error.to_string())?;
        if !(200..300).contains(&response.status) {
            return Err(format!(
                "module request {url} failed with HTTP {}",
                response.status
            ));
        }
        if response.body.len() > self.policy.max_script_bytes {
            return Err(format!(
                "module {url} is {} bytes, over the {} byte limit",
                response.body.len(),
                self.policy.max_script_bytes
            ));
        }
        Ok(String::from_utf8_lossy(&response.body).into_owned())
    }
}

/// Evaluate one entry module and its static dependency graph.
pub fn run_entry_module(
    page: &Page,
    page_url: &str,
    entry_id: &str,
    entry_base_url: &str,
    code: &str,
    policy: &ScriptPolicy,
    now: u64,
    runtime: &mut dyn JsRuntime,
) -> ModuleReport {
    let mut graph = Graph {
        page,
        page_url,
        policy,
        now,
        runtime,
        loaded: HashMap::new(),
        visiting: HashSet::new(),
        report: ModuleReport::default(),
    };
    if let Err(message) = graph.visit(entry_id, entry_base_url, Some(code), 0) {
        graph.report.failures.push(ModuleFailure {
            source: entry_id.to_string(),
            message,
        });
    }
    graph.report
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::net::{HeaderMap, HttpResponse, Network, ScriptedTransport};
    use crate::runtime::test_support::RecordingRuntime;

    fn response(status: u16, body: &[u8]) -> HttpResponse {
        HttpResponse {
            status,
            status_text: String::new(),
            headers: HeaderMap::new(),
            body: body.to_vec(),
            url: String::new(),
            from_cache: false,
        }
    }

    #[test]
    fn lowers_static_imports_exports_and_collects_dependencies() {
        let transformed = transform_module(
            "import { add, sub as minus } from \"/math.js\";\n\
             import label, * as all from \"https://cdn.example.test/lib.js\";\n\
             import \"/side.js\";\n\
             export const answer = add(1, 2);\n\
             export const name = label;\n\
             export const diff = minus(3, 1);\n\
             export { answer as total };\n",
        )
        .unwrap();
        assert_eq!(
            transformed.deps,
            vec![
                "/math.js".to_string(),
                "https://cdn.example.test/lib.js".to_string(),
                "/side.js".to_string()
            ]
        );
        assert!(transformed
            .body
            .contains("var all = __jawn_module(\"https://cdn.example.test/lib.js\");"));
        assert!(!transformed.body.contains("var {add"));
        assert!(!transformed.body.contains("var label ="));
        assert!(transformed
            .body
            .contains("const answer = __jawn_module(\"/math.js\").add(1, 2);"));
        assert!(transformed
            .body
            .contains("const name = __jawn_module(\"https://cdn.example.test/lib.js\").default;"));
        assert!(transformed
            .body
            .contains("const diff = __jawn_module(\"/math.js\").sub(3, 1);"));
        assert!(transformed.body.contains(
            "Object.defineProperty(__exports, \"answer\", { enumerable: true, configurable: true, get: function () { return answer; } });"
        ));
        assert!(transformed.body.contains(
            "Object.defineProperty(__exports, \"total\", { enumerable: true, configurable: true, get: function () { return answer; } });"
        ));
        assert!(!transformed.body.contains("__exports.answer = answer;"));
        assert_eq!(
            static_imports("import \"/a.js\";\nexport * from \"/b.js\";").unwrap(),
            vec!["/a.js".to_string(), "/b.js".to_string()]
        );
    }

    #[test]
    fn lowers_literal_dynamic_imports_and_rejects_runtime_specifiers() {
        let transformed = transform_module(
            "const lazy = import(\"/lazy.js\");\n\
             const other = import('./other.js');\n\
             const text = \"import(\\\"/not-a-dep.js\\\")\";\n\
             const comment = 1; // import(\"/comment.js\")\n\
             const runtime = import(name);\n",
        )
        .unwrap();
        assert_eq!(
            transformed.deps,
            vec!["/lazy.js".to_string(), "./other.js".to_string()]
        );
        assert!(transformed.body.contains("__jawn_import(\"/lazy.js\")"));
        assert!(transformed.body.contains("__jawn_import(\"./other.js\")"));
        assert!(transformed.body.contains("__jawn_import(name)"));
        assert!(transformed
            .body
            .contains("\"import(\\\"/not-a-dep.js\\\")\""));
        assert!(transformed.body.contains("// import(\"/comment.js\")"));
    }

    #[test]
    fn evaluates_dynamic_import_dependencies_before_the_entry() {
        let mut page = Page::parse("<div></div>");
        page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(
            200,
            b"export const lazy = 7;",
        ))]));
        let mut runtime = RecordingRuntime::new();
        let report = run_entry_module(
            &page,
            "https://example.test/index.html",
            "https://example.test/index.html#inline-module-0",
            "https://example.test/index.html",
            "const value = import(\"/lazy.js\");\nexport const total = value;\n",
            &ScriptPolicy::house().allow_origin("https://example.test"),
            0,
            &mut runtime,
        );
        assert!(report.failures.is_empty(), "{report:?}");
        assert_eq!(report.evaluated, 2);
        assert!(runtime.evals[0].contains("const lazy = 7;"));
        let entry = runtime.evals.last().unwrap();
        assert!(entry.contains("__jawn_import(\"/lazy.js\")"));
        assert!(entry.contains("__JAWN_DEPS__"));
        assert!(entry.contains("https://example.test/lazy.js"));
    }

    #[test]
    fn multi_name_and_mixed_declarators_export_every_binding() {
        let transformed = transform_module(
            "export const a = 1, b = \"x, y\", c;\n\
             export let first = f(1, 2), second = 3;\n\
             export var one, two = one;\n",
        )
        .unwrap();
        let body = &transformed.body;
        for name in ["a", "b", "c", "first", "second", "one", "two"] {
            assert!(
                body.contains(&format!(
                    "Object.defineProperty(__exports, \"{name}\", {{ enumerable: true, configurable: true, get: function () {{ return {name}; }} }});"
                )),
                "missing export getter for {name}:\n{body}"
            );
        }
        assert!(body.contains("const a = 1, b = \"x, y\", c;"));
        assert!(transform_module("export const { a } = obj;").is_err());
        assert!(transform_module("export const [a, b] = list;").is_err());
    }

    #[test]
    fn rejects_unsupported_module_syntax_as_a_contained_error() {
        assert!(transform_module("export default;").is_err());
        assert!(transform_module("import { a } \n from").is_err());
        assert!(transform_module("export bogus;").is_err());
    }

    #[test]
    fn evaluates_dependencies_before_the_entry_and_registers_exports() {
        let mut page = Page::parse("<div></div>");
        page.network = Network::with_transport(ScriptedTransport::new(vec![
            Ok(response(200, b"export const base = 40;")),
            Ok(response(200, b"export default 2;")),
        ]));
        let mut runtime = RecordingRuntime::new();
        let code = "import { base } from \"/base.js\";\n\
                    import two from \"/two.js\";\n\
                    export const total = base + two;\n";
        let report = run_entry_module(
            &page,
            "https://example.test/index.html",
            "https://example.test/index.html#inline-module-0",
            "https://example.test/index.html",
            code,
            &ScriptPolicy::house().allow_origin("https://example.test"),
            0,
            &mut runtime,
        );
        assert!(report.failures.is_empty(), "{report:?}");
        assert_eq!(report.evaluated, 3);
        assert_eq!(runtime.evals.len(), 3);
        assert!(runtime.evals[0].contains("const base = 40;"));
        assert!(runtime.evals[1].contains("__exports.default = 2"));
        assert!(runtime.evals[2].contains(
            "const total = __jawn_module(\"/base.js\").base + __jawn_module(\"/two.js\").default;"
        ));
        assert!(runtime.evals[0].contains("globalThis.__jawn_modules"));
    }

    #[test]
    fn exports_are_live_getters_and_imports_read_through_the_registry() {
        let transformed = transform_module(
            "import { count, bump as inc } from \"/counter.js\";\n\
             export let total = count;\n\
             export function bump() { inc(); total = count; }\n\
             export { count as current };\n\
             export * from \"/extra.js\";\n\
             export { count as again } from \"/counter.js\";\n\
             export default total;\n",
        )
        .unwrap();
        let body = &transformed.body;
        assert!(body.contains(
            "let total = __jawn_module(\"/counter.js\").count;"
        ));
        assert!(body.contains(
            "function bump() { __jawn_module(\"/counter.js\").bump(); total = __jawn_module(\"/counter.js\").count; }"
        ));
        assert!(body.contains(
            "Object.defineProperty(__exports, \"total\", { enumerable: true, configurable: true, get: function () { return total; } });"
        ));
        assert!(body.contains(
            "Object.defineProperty(__exports, \"bump\", { enumerable: true, configurable: true, get: function () { return bump; } });"
        ));
        assert!(body.contains(
            "Object.defineProperty(__exports, \"current\", { enumerable: true, configurable: true, get: function () { return __jawn_module(\"/counter.js\").count; } });"
        ));
        assert!(body.contains(
            "Object.defineProperty(__exports, \"again\", { enumerable: true, configurable: true, get: function () { return __jawn_module(\"/counter.js\").count; } });"
        ));
        assert!(body.contains("Object.keys(src)"), "star re-export forwards live");
        assert!(body.contains(
            "Object.defineProperty(__exports, \"default\", { enumerable: true, configurable: true, get: function () { return total; } });"
        ));
        assert!(!body.contains("__exports.total = total;"));
    }

    #[test]
    fn deny_remote_modules_refuses_cross_origin_graphs() {
        let page = Page::parse("<div></div>");
        let mut runtime = RecordingRuntime::new();
        let report = run_entry_module(
            &page,
            "https://example.test/index.html",
            "https://example.test/index.html#inline-module-0",
            "https://example.test/index.html",
            "import { x } from \"https://cdn.example.test/lib.js\";\nconsole.log(x);",
            &ScriptPolicy::house()
                .allow_origin("https://cdn.example.test")
                .deny_remote_modules(),
            0,
            &mut runtime,
        );
        assert!(
            report
                .failures
                .iter()
                .any(|failure| failure.message.contains("not allowed")),
            "{report:?}"
        );
        assert_eq!(report.evaluated, 0);

        let mut runtime = RecordingRuntime::new();
        let same_origin = run_entry_module(
            &page,
            "https://example.test/index.html",
            "https://example.test/index.html#inline-module-0",
            "https://example.test/index.html",
            "export const x = 1;",
            &ScriptPolicy::house().deny_remote_modules(),
            0,
            &mut runtime,
        );
        assert!(same_origin.failures.is_empty(), "{same_origin:?}");
        assert_eq!(same_origin.evaluated, 1);
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn live_bindings_reflect_mutation_under_jawnjs() {
        use crate::jawnjs_backend::JawnJsRuntime;
        use crate::runtime::JsValue;
        let mut page = Page::parse("<div></div>");
        page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(
            200,
            b"export let count = 0;\nexport function bump() { count = count + 1; }",
        ))]));
        let mut runtime = JawnJsRuntime::new().unwrap();
        let code = "import { count, bump } from \"/counter.js\";\n\
                    bump();\n\
                    export const after = count;\n";
        let report = run_entry_module(
            &page,
            "https://example.test/index.html",
            "https://example.test/index.html#inline-module-0",
            "https://example.test/index.html",
            code,
            &ScriptPolicy::house().allow_origin("https://example.test"),
            0,
            &mut runtime,
        );
        assert!(report.failures.is_empty(), "{report:?}");
        let after = runtime
            .eval(
                "globalThis.__jawn_modules[\"https://example.test/index.html#inline-module-0\"].after",
            )
            .unwrap();
        assert_eq!(after, JsValue::Number(1.0));
        let count = runtime
            .eval(
                "globalThis.__jawn_modules[\"https://example.test/counter.js\"].count",
            )
            .unwrap();
        assert_eq!(count, JsValue::Number(1.0));
    }

    #[test]
    fn imported_bindings_keep_strings_comments_and_member_access_intact() {
        let transformed = transform_module(
            "import { value } from \"/mod.js\";\n\
             const obj = { value: 1, nested: { value } };\n\
             const text = \"value\";\n\
             // value in a comment\n\
             const other = obj.value + value;\n",
        )
        .unwrap();
        let body = &transformed.body;
        assert!(body.contains("const obj = { value: 1, nested: { value: __jawn_module(\"/mod.js\").value } };"));
        assert!(body.contains("const text = \"value\";"));
        assert!(body.contains("// value in a comment"));
        assert!(body.contains(
            "const other = obj.value + __jawn_module(\"/mod.js\").value;"
        ));
    }

    #[test]
    fn reports_module_cycles_origin_refusals_and_http_failures() {
        let mut page = Page::parse("<div></div>");
        page.network = Network::with_transport(ScriptedTransport::new(vec![
            Ok(response(200, b"import \"/b.js\";\nexport const a = 1;")),
            Ok(response(200, b"import \"/a.js\";\nexport const b = 2;")),
        ]));
        let mut runtime = RecordingRuntime::new();
        let report = run_entry_module(
            &page,
            "https://example.test/index.html",
            "https://example.test/a.js",
            "https://example.test/a.js",
            "import \"/b.js\";\nexport const a = 1;",
            &ScriptPolicy::house().allow_origin("https://example.test"),
            0,
            &mut runtime,
        );
        assert!(report.failures.iter().any(|failure| failure.message.contains("cycle")));

        let mut page = Page::parse("<div></div>");
        page.network = Network::with_transport(ScriptedTransport::new(vec![Ok(response(500, b""))]));
        let mut runtime = RecordingRuntime::new();
        let report = run_entry_module(
            &page,
            "https://example.test/index.html",
            "/entry.js",
            "https://example.test/entry.js",
            "import \"https://elsewhere.test/mod.js\";\nexport const x = 1;",
            &ScriptPolicy::house().allow_origin("https://example.test"),
            0,
            &mut runtime,
        );
        assert!(report.failures.iter().any(|failure| failure.message.contains("not allowed")));
    }

    #[test]
    fn namespace_re_export_keeps_the_namespace_object_live() {
        let transformed = transform_module(
            "export * as nested from \"./nested.js\";\n\
             export { default as thing } from \"./thing.js\";\n",
        )
        .unwrap();
        assert_eq!(
            transformed.deps,
            vec!["./nested.js".to_string(), "./thing.js".to_string()]
        );
        assert!(transformed
            .body
            .contains("Object.defineProperty(__exports, \"nested\""));
        assert!(transformed
            .body
            .contains("__jawn_module(\"./nested.js\")"));
        assert!(transformed
            .body
            .contains("Object.defineProperty(__exports, \"thing\""));
        assert!(transformed.body.contains("__jawn_module(\"./thing.js\").default"));
        assert!(transform_module("export * as from \"./x.js\";").is_err());
        assert!(transform_module("export * from \"./x.js\";").is_ok());
        assert_eq!(
            static_imports("export * as ns from \"./a.js\";").unwrap(),
            vec!["./a.js".to_string()]
        );
    }
}
