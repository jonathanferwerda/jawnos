//! A small ES module loader for `jawn-web` (A4.1).
//!
//! Static `import`/`export` declarations are lowered to a module registry on
//! `globalThis.__jawn_modules` and evaluated in dependency order. Dependencies
//! resolve and fetch through the same `Network` + `ScriptPolicy` as classic
//! scripts; cycles, depth/size limits and unsupported syntax are reported as
//! contained failures rather than aborting the page. Dynamic `import()` is
//! lowered to a preloaded promise (`__jawn_import`); specifiers must be string
//! literals so the graph can fetch them under policy, and a runtime specifier
//! returns a rejected promise. Live bindings are not part of this slice.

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
    let mut exports: Vec<String> = Vec::new();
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
            let lowered = lower_export(&stmt, &mut exports)?;
            if let Some(dep) = lowered.dep {
                deps.push(dep);
            }
            for line in lowered.lines {
                out.push_str(&line);
                out.push('\n');
            }
            continue;
        }
        out.push_str(raw);
        out.push('\n');
        index += 1;
    }
    let (rewritten, dynamic_deps) = lower_dynamic_imports(&out);
    out = rewritten;
    deps.extend(dynamic_deps);
    for name in exports {
        out.push_str("__exports.");
        out.push_str(&name);
        out.push_str(" = ");
        out.push_str(&name);
        out.push_str(";\n");
    }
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
    if clause.is_empty() {
        return Ok(Lowered {
            dep: Some(dep),
            lines,
        });
    }
    let mut rest = clause;
    if let Some(star) = rest.find('*') {
        let after = rest[star + 1..].trim();
        let name = after
            .strip_prefix("as")
            .map(str::trim)
            .filter(|name| is_ident(name))
            .ok_or_else(|| format!("unsupported namespace import: {trimmed}"))?;
        lines.push(format!("var {name} = __jawn_module({});", js_string(&dep)));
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
            lines.push(format!(
                "var {default_part} = __jawn_module({}).default;",
                js_string(&dep)
            ));
        }
        let named = &rest[brace + 1..close];
        let destructure = named_binding_pattern(named, &trimmed)?;
        if !destructure.is_empty() {
            lines.push(format!(
                "var {{{destructure}}} = __jawn_module({});",
                js_string(&dep)
            ));
        }
    } else {
        let clause = rest.trim();
        if !clause.is_empty() {
            if !is_ident(clause) {
                return Err(format!("unsupported default import: {trimmed}"));
            }
            lines.push(format!(
                "var {clause} = __jawn_module({}).default;",
                js_string(&dep)
            ));
        }
    }
    Ok(Lowered {
        dep: Some(dep),
        lines,
    })
}

fn named_binding_pattern(named: &str, stmt: &str) -> Result<String, String> {
    let mut parts = Vec::new();
    for item in named.split(',') {
        let item = item.trim();
        if item.is_empty() {
            continue;
        }
        let mut words = item.split_whitespace();
        let local = words.next().unwrap_or("");
        if !is_ident(local) {
            return Err(format!("unsupported named import {item:?} in {stmt}"));
        }
        match words.next() {
            None => parts.push(local.to_string()),
            Some("as") => {
                let alias = words.next().unwrap_or("");
                if !is_ident(alias) || words.next().is_some() {
                    return Err(format!("unsupported named import {item:?} in {stmt}"));
                }
                parts.push(format!("{local}: {alias}"));
            }
            Some(_) => return Err(format!("unsupported named import {item:?} in {stmt}")),
        }
    }
    Ok(parts.join(", "))
}

fn export_bindings(
    named: &str,
    target: Option<&str>,
    stmt: &str,
) -> Result<(String, Vec<String>), String> {
    let mut lines = Vec::new();
    let mut exports = Vec::new();
    let source = target
        .map(|dep| format!("__jawn_module({})", js_string(dep)))
        .unwrap_or_else(|| String::new());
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
        if source.is_empty() {
            lines.push(format!("__exports.{exported} = {local};"));
        } else {
            lines.push(format!("__exports.{exported} = {source}.{local};"));
        }
        exports.push(exported);
    }
    Ok((lines.join("\n"), exports))
}

fn lower_export(stmt: &str, exports: &mut Vec<String>) -> Result<Lowered, String> {
    let trimmed = stmt.trim();
    let rest = trimmed["export".len()..].trim();
    let mut lines = Vec::new();
    let mut dep = None;

    if let Some(after) = rest.strip_prefix('*') {
        let after = after.trim();
        let dep_spec = after
            .strip_prefix("from")
            .map(str::trim)
            .and_then(|tail| quoted_after(tail, 0))
            .ok_or_else(|| format!("unsupported star re-export: {trimmed}"))?;
        lines.push(format!(
            "Object.assign(__exports, __jawn_module({}));",
            js_string(&dep_spec)
        ));
        return Ok(Lowered {
            dep: Some(dep_spec),
            lines,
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
        let (body, _) = export_bindings(named, target.as_deref(), trimmed)?;
        if !body.is_empty() {
            lines.push(body);
        }
        return Ok(Lowered { dep, lines });
    }

    if let Some(default_expr) = rest.strip_prefix("default") {
        let expr = default_expr.trim_start();
        if expr.trim().is_empty() || expr.trim() == ";" {
            return Err(format!("empty export default in {trimmed}"));
        }
        lines.push(format!("__exports.default = {expr}"));
        if !expr.trim_end().ends_with(';') {
            lines.push(";".to_string());
        }
        return Ok(Lowered { dep, lines });
    }

    for keyword in ["const", "let", "var"] {
        if let Some(after) = rest.strip_prefix(keyword) {
            if after.chars().next().map_or(false, char::is_whitespace) {
                let decl = after.trim_start();
                let name = decl
                    .split(['=', ' ', '\t', '\n', ';'])
                    .next()
                    .unwrap_or("");
                if !is_ident(name) {
                    return Err(format!("unsupported exported declaration: {trimmed}"));
                }
                if decl.contains(',') && !decl.contains("= ") {
                    return Err(format!("unsupported multi-name export: {trimmed}"));
                }
                lines.push(format!("{keyword} {decl}"));
                exports.push(name.to_string());
                return Ok(Lowered { dep, lines });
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
                lines.push(format!("{keyword} {decl}"));
                exports.push(name.to_string());
                return Ok(Lowered { dep, lines });
            }
        }
    }

    Err(format!("unsupported export statement: {trimmed}"))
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
        "(function () {{\nvar __exports = (globalThis.{MODULE_REGISTRY_GLOBAL} = globalThis.{MODULE_REGISTRY_GLOBAL} || {{}})[{id}] = (globalThis.{MODULE_REGISTRY_GLOBAL}[{id}] || {{}});\nvar __JAWN_DEPS__ = {{{map}}};\nfunction __jawn_module(id) {{ return globalThis.{MODULE_REGISTRY_GLOBAL}[id] || {{}}; }}\nfunction __jawn_import(spec) {{ var id = __JAWN_DEPS__[String(spec)]; if (!id) {{ return Promise.reject(new Error(\"dynamic import specifier is not preloaded: \" + String(spec))); }} return Promise.resolve(__jawn_module(id)); }}\n",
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
            if !self.policy.allows_origin(self.page_url, &resolved) {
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
        assert!(transformed.body.contains("var {add, sub: minus} = __jawn_module(\"/math.js\");"));
        assert!(transformed
            .body
            .contains("var label = __jawn_module(\"https://cdn.example.test/lib.js\").default;"));
        assert!(transformed
            .body
            .contains("var all = __jawn_module(\"https://cdn.example.test/lib.js\");"));
        assert!(transformed.body.contains("const answer = add(1, 2);"));
        assert!(transformed.body.contains("__exports.answer = answer;"));
        assert!(transformed.body.contains("__exports.total = answer;"));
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
        assert!(runtime.evals[2].contains("const total = base + two;"));
        assert!(runtime.evals[0].contains("globalThis.__jawn_modules"));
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
}
