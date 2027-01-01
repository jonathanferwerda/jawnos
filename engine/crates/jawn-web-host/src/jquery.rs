//! Native jQuery-compatible core for `jawn-web` page scripts (A4.8).
//!
//! Option B of A4.8: JawnOS does not embed or fetch upstream jQuery. The
//! selector, filtering, traversal and containment operations are Rust host
//! functions over the live `Dom`; `JQUERY_SHIM_JS` is the small collection
//! wrapper that exposes `$`/`jQuery` and delegates every mutation to the
//! existing native `__jawn_dom_*` bindings. It runs on both the embedded VM
//! and `jawnjs`.
//!
//! This is the native-core surface: `$`/`jQuery` selection (including the
//! jQuery extension pseudo-classes such as `:visible`, `:first` and `:eq`),
//! traversal, attributes/classes/text/value/html, DOM insertion/removal,
//! CSS/dimensions, events, data, Deferred/Ajax, animated effects, wrapping,
//! queues and the static utilities and plugin extension surface.
//!
//! The A4.8.5 measurements are the remaining verification item.

use crate::dom::{compile_selector, Dom, NodeId, DOCUMENT};
use crate::policy::JQueryPolicy;
use crate::runtime::{JsError, JsRuntime, JsValue};

use super::{arg_optional_id, arg_str, ids_json, DomSlot};

/// Version of the native jQuery-compatible surface (A4.8.4 capability report).
pub const JQUERY_VERSION: &str = "jawnos-native-1";

/// Capability report for the host/diagnostics seam. Mirrors the `$`/`jQuery`
/// version and feature rows the native core installs, and whether the page
/// policy enabled it.
pub fn capability_report(enabled: bool) -> String {
    format!(
        "{{\"name\":\"jawnos-jquery\",\"version\":\"{}\",\"enabled\":{},\"features\":[\"selection\",\"selector-extensions\",\"traversal\",\"dom\",\"css\",\"dimensions\",\"events\",\"data\",\"deferred\",\"ajax\",\"effects\",\"wrapping\",\"queue\",\"utilities\",\"plugins\"]}}",
        JQUERY_VERSION,
        if enabled { "true" } else { "false" }
    )
}

/// API rows the native core implements. `scripts/jquery_api_inventory.pl`
/// reads this list, so the compatibility matrix reports `implemented` from
/// the code rather than a second hand-maintained table.
#[allow(dead_code)] // read by scripts/jquery_api_inventory.pl
pub const JQUERY_SUPPORTED_API: &[&str] = &[
    // core / utilities
    "ready",
    "each",
    "map",
    "grep",
    "extend",
    "trim",
    "isArray",
    "isFunction",
    "isPlainObject",
    "contains",
    "data",
    "removeData",
    "noConflict",
    "parseHTML",
    "proxy",
    "isNumeric",
    "isWindow",
    "isEmptyObject",
    "isXMLDoc",
    "type",
    "now",
    "makeArray",
    "unique",
    "uniqueSort",
    "noop",
    "camelCase",
    "nodeName",
    "escapeSelector",
    "parseJSON",
    "hasData",
    "inArray",
    "merge",
    "Event",
    "queue",
    "dequeue",
    // deferred / Ajax
    "Deferred",
    "when",
    "then",
    "done",
    "fail",
    "always",
    "progress",
    "state",
    "promise",
    "pipe",
    "ajax",
    "ajaxSetup",
    "ajaxPrefilter",
    "post",
    "getJSON",
    "getScript",
    "param",
    "serialize",
    "serializeArray",
    "load",
    // selection / traversal
    "find",
    "children",
    "parent",
    "parents",
    "closest",
    "siblings",
    "next",
    "prev",
    "nextAll",
    "prevAll",
    "nextUntil",
    "prevUntil",
    "parentsUntil",
    "filter",
    "not",
    "is",
    "has",
    "eq",
    "first",
    "last",
    "slice",
    "add",
    "addBack",
    "end",
    "index",
    "get",
    "toArray",
    // attributes / DOM
    "attr",
    "removeAttr",
    "prop",
    "removeProp",
    "addClass",
    "removeClass",
    "toggleClass",
    "hasClass",
    "val",
    "text",
    "html",
    "append",
    "prepend",
    "after",
    "before",
    "appendTo",
    "prependTo",
    "insertAfter",
    "insertBefore",
    "remove",
    "empty",
    "clone",
    "replaceWith",
    "wrap",
    "unwrap",
    "wrapAll",
    "wrapInner",
    "detach",
    "contents",
    "replaceAll",
    // CSS / layout
    "css",
    "width",
    "height",
    "innerWidth",
    "innerHeight",
    "outerWidth",
    "outerHeight",
    "offset",
    "position",
    "scrollTop",
    "scrollLeft",
    // effects (non-animated first slice)
    "show",
    "hide",
    "toggle",
    "delay",
    "animate",
    "stop",
    "finish",
    "fadeIn",
    "fadeOut",
    "fadeToggle",
    "fadeTo",
    "slideDown",
    "slideUp",
    "slideToggle",
    // widgets (stubs: classes + stored options, no drag physics yet)
    "draggable",
    "droppable",
    "resizable",
    // events
    "on",
    "off",
    "one",
    "bind",
    "unbind",
    "delegate",
    "undelegate",
    "trigger",
    "triggerHandler",
    "click",
    "dblclick",
    "change",
    "input",
    "submit",
    "keydown",
    "keyup",
    "keypress",
    "focus",
    "blur",
    "mousedown",
    "mouseup",
    "mousemove",
    "mouseover",
    "mouseout",
    "mouseenter",
    "mouseleave",
    "hover",
    "scroll",
    "resize",
];

macro_rules! jquery_host {
    ($runtime:expr, $slot:expr, $name:literal, |$dom:ident, $args:ident| $body:expr) => {{
        let slot = $slot.clone();
        $runtime.define_host_function(
            $name,
            Box::new(move |args| {
                crate::hardening::with_host_boundary(args, 0, usize::MAX, |arguments| {
                    let $args = arguments.values();
                    slot.with_dom(|$dom| $body)
                })
            }),
        )?;
    }};
}

fn parse_ids(text: &str, what: &str) -> Result<Vec<NodeId>, JsError> {
    let trimmed = text.trim();
    if !trimmed.starts_with('[') || !trimmed.ends_with(']') {
        return Err(JsError::new(format!("{what} must be an id list")));
    }
    let inner = trimmed[1..trimmed.len() - 1].trim();
    if inner.is_empty() {
        return Ok(Vec::new());
    }
    let mut out = Vec::new();
    for part in inner.split(',') {
        let id: NodeId = part
            .trim()
            .parse()
            .map_err(|_| JsError::new(format!("{what} contains a bad node id")))?;
        out.push(id);
    }
    if out.len() > 100_000 {
        return Err(JsError::new(format!("{what} has too many node ids")));
    }
    Ok(out)
}

/// Decode a JSON array of strings (`JSON.stringify` of the delegated selectors
/// cached by the jQuery event group) without a serde dependency.
fn parse_json_string_array(text: &str) -> Result<Vec<String>, JsError> {
    let trimmed = text.trim();
    if !trimmed.starts_with('[') || !trimmed.ends_with(']') {
        return Err(JsError::new("selectors must be a JSON string array"));
    }
    let chars: Vec<char> = trimmed.chars().collect();
    let end = chars.len() - 1;
    let mut out = Vec::new();
    let mut i = 1;
    while i < end {
        while i < end && (chars[i].is_whitespace() || chars[i] == ',') {
            i += 1;
        }
        if i >= end {
            break;
        }
        if chars[i] != '"' {
            return Err(JsError::new("selectors must be a JSON string array"));
        }
        i += 1;
        let mut value = String::new();
        while i < end {
            let ch = chars[i];
            if ch == '"' {
                i += 1;
                break;
            }
            if ch == '\\' {
                i += 1;
                if i >= end {
                    break;
                }
                let escape = chars[i];
                i += 1;
                match escape {
                    '"' => value.push('"'),
                    '\\' => value.push('\\'),
                    '/' => value.push('/'),
                    'b' => value.push('\u{0008}'),
                    'f' => value.push('\u{000c}'),
                    'n' => value.push('\n'),
                    'r' => value.push('\r'),
                    't' => value.push('\t'),
                    'u' => {
                        if i + 4 <= end {
                            let hex: String = chars[i..i + 4].iter().collect();
                            if let Ok(code) = u32::from_str_radix(&hex, 16) {
                                if let Some(ch) = char::from_u32(code) {
                                    value.push(ch);
                                }
                            }
                            i += 4;
                        }
                    }
                    other => value.push(other),
                }
            } else {
                value.push(ch);
                i += 1;
            }
        }
        out.push(value);
    }
    Ok(out)
}

fn push_unique(out: &mut Vec<NodeId>, id: NodeId) {
    if !out.contains(&id) {
        out.push(id);
    }
}

fn valid_node(dom: &Dom, id: NodeId) -> bool {
    id < dom.len()
}

fn json_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

/// Install the native jQuery host functions and the collection shim.
pub(super) fn install_jquery_bindings(
    runtime: &mut dyn JsRuntime,
    slot: &DomSlot,
    policy: Option<&JQueryPolicy>,
) -> Result<(), JsError> {
    let (max_animations, max_queue) = policy
        .map(|policy| (policy.max_animations, policy.max_queue))
        .unwrap_or((JQueryPolicy::house().max_animations, JQueryPolicy::house().max_queue));
    let limits = format!(
        "{{\"version\":\"{}\",\"max_animations\":{},\"max_queue\":{}}}",
        JQUERY_VERSION, max_animations, max_queue
    );
    runtime.define_host_function(
        "__jawn_jquery_limits",
        Box::new(move |_args| Ok(JsValue::String(limits.clone()))),
    )?;
    jquery_host!(runtime, slot, "__jawn_jquery_select", |dom, args| {
        let root = arg_optional_id(args, 0, "root")?.unwrap_or(DOCUMENT);
        let selector = arg_str(args, 1, "selector")?;
        if selector.trim().is_empty() || root >= dom.len() {
            return Ok(JsValue::String("[]".to_string()));
        }
        let Some(parsed) = compile_selector(&selector) else {
            return Ok(JsValue::String("[]".to_string()));
        };
        let mut out = Vec::new();
        for node in dom.descendants(root) {
            if dom.is_element(node) && dom.matches_compiled(node, &parsed) {
                push_unique(&mut out, node);
            }
        }
        Ok(JsValue::String(ids_json(&out)))
    });

    jquery_host!(runtime, slot, "__jawn_jquery_filter", |dom, args| {
        let ids = parse_ids(&arg_str(args, 0, "nodes")?, "nodes")?;
        let selector = arg_str(args, 1, "selector")?;
        let mut out = Vec::new();
        if !selector.trim().is_empty() {
            if let Some(parsed) = compile_selector(&selector) {
                for id in ids {
                    if valid_node(dom, id) && dom.is_element(id) && dom.matches_compiled(id, &parsed) {
                        push_unique(&mut out, id);
                    }
                }
            }
        }
        Ok(JsValue::String(ids_json(&out)))
    });

    jquery_host!(runtime, slot, "__jawn_jquery_matches_any", |dom, args| {
        let ids = parse_ids(&arg_str(args, 0, "nodes")?, "nodes")?;
        let selector = arg_str(args, 1, "selector")?;
        if selector.trim().is_empty() {
            return Ok(JsValue::Bool(false));
        }
        let Some(parsed) = compile_selector(&selector) else {
            return Ok(JsValue::Bool(false));
        };
        let matched = ids.into_iter().any(|id| {
            valid_node(dom, id) && dom.is_element(id) && dom.matches_compiled(id, &parsed)
        });
        Ok(JsValue::Bool(matched))
    });

    jquery_host!(runtime, slot, "__jawn_jquery_closest", |dom, args| {
        let ids = parse_ids(&arg_str(args, 0, "nodes")?, "nodes")?;
        let selector = arg_str(args, 1, "selector")?;
        let mut out = Vec::new();
        if !selector.trim().is_empty() {
            if let Some(parsed) = compile_selector(&selector) {
                for id in ids {
                    let mut current = if valid_node(dom, id) { Some(id) } else { None };
                    while let Some(node) = current {
                        if dom.is_element(node) && dom.matches_compiled(node, &parsed) {
                            push_unique(&mut out, node);
                            break;
                        }
                        current = dom.parent(node);
                    }
                }
            }
        }
        Ok(JsValue::String(ids_json(&out)))
    });

    jquery_host!(runtime, slot, "__jawn_jquery_children", |dom, args| {
        let ids = parse_ids(&arg_str(args, 0, "nodes")?, "nodes")?;
        let selector = arg_str(args, 1, "selector")?;
        let filter = !selector.trim().is_empty();
        let parsed = if filter { compile_selector(&selector) } else { None };
        let mut out = Vec::new();
        for id in ids {
            if !valid_node(dom, id) {
                continue;
            }
            for child in dom.element_children(id) {
                if !filter
                    || parsed
                        .as_ref()
                        .map_or(false, |parsed| dom.matches_compiled(child, parsed))
                {
                    push_unique(&mut out, child);
                }
            }
        }
        Ok(JsValue::String(ids_json(&out)))
    });

    jquery_host!(runtime, slot, "__jawn_jquery_parents", |dom, args| {
        let ids = parse_ids(&arg_str(args, 0, "nodes")?, "nodes")?;
        let selector = arg_str(args, 1, "selector")?;
        let filter = !selector.trim().is_empty();
        let parsed = if filter { compile_selector(&selector) } else { None };
        let mut out = Vec::new();
        for id in ids {
            if !valid_node(dom, id) {
                continue;
            }
            let mut current = dom.parent(id);
            while let Some(node) = current {
                if node == DOCUMENT {
                    break;
                }
                if dom.is_element(node)
                    && (!filter
                        || parsed
                            .as_ref()
                            .map_or(false, |parsed| dom.matches_compiled(node, parsed)))
                {
                    push_unique(&mut out, node);
                }
                current = dom.parent(node);
            }
        }
        Ok(JsValue::String(ids_json(&out)))
    });

    jquery_host!(runtime, slot, "__jawn_jquery_contains", |dom, args| {
        let parent = arg_optional_id(args, 0, "parent")?;
        let child = arg_optional_id(args, 1, "child")?;
        let (Some(parent), Some(child)) = (parent, child) else {
            return Ok(JsValue::Bool(false));
        };
        if parent == child || !valid_node(dom, parent) || !valid_node(dom, child) {
            return Ok(JsValue::Bool(false));
        }
        let mut current = dom.parent(child);
        while let Some(node) = current {
            if node == parent {
                return Ok(JsValue::Bool(true));
            }
            if node == DOCUMENT {
                break;
            }
            current = dom.parent(node);
        }
        Ok(JsValue::Bool(false))
    });

    jquery_host!(runtime, slot, "__jawn_jquery_data_attrs", |dom, args| {
        let id = arg_optional_id(args, 0, "node")?;
        let Some(id) = id.filter(|&id| valid_node(dom, id)) else {
            return Ok(JsValue::String("{}".to_string()));
        };
        let mut parts = Vec::new();
        for (name, value) in dom.attrs(id) {
            if name.starts_with("data-") {
                parts.push(format!(
                    "\"{}\":\"{}\"",
                    json_escape(name),
                    json_escape(value)
                ));
            }
        }
        Ok(JsValue::String(format!("{{{}}}", parts.join(","))))
    });

    // Batch delegated event matching (job 00001138): the Manager registers
    // ~2k `$(document).on('click', selector, fn)` handlers. Evaluate every
    // delegated selector of one (delegate node, event) in a single host call
    // against the target's ancestor path, compiling each selector once from
    // the per-thread cache, and return the matched node id (or -1) per entry
    // in order. Matches the old `target.closest(selector)` plus
    // `contains(delegate, matched)` pair: the walk stops before the delegate,
    // so only strict descendants match.
    jquery_host!(runtime, slot, "__jawn_jquery_delegate_matches", |dom, args| {
        let delegate = arg_optional_id(args, 0, "delegate")?;
        let target = arg_optional_id(args, 1, "target")?;
        let selectors = parse_json_string_array(&arg_str(args, 2, "selectors")?)?;
        let mut path: Vec<NodeId> = Vec::new();
        if let (Some(delegate), Some(target)) = (delegate, target) {
            if valid_node(dom, delegate) && valid_node(dom, target) {
                let mut current = Some(target);
                while let Some(node) = current {
                    if node == delegate {
                        break;
                    }
                    if node == DOCUMENT {
                        // The delegate is not an ancestor of the target.
                        path.clear();
                        break;
                    }
                    if dom.is_element(node) {
                        path.push(node);
                    }
                    current = dom.parent(node);
                }
            }
        }
        let mut out = Vec::with_capacity(selectors.len());
        for selector in &selectors {
            let mut matched: i64 = -1;
            if !selector.trim().is_empty() {
                if let Some(parsed) = compile_selector(selector) {
                    for &node in &path {
                        if dom.matches_compiled(node, &parsed) {
                            matched = node as i64;
                            break;
                        }
                    }
                }
            }
            out.push(matched.to_string());
        }
        Ok(JsValue::String(format!("[{}]", out.join(","))))
    });

    runtime.eval(JQUERY_SHIM_JS)?;
    runtime.drain_jobs()?;
    Ok(())
}

/// The native-backed `$`/`jQuery` collection surface. Runs on `jawnjs`;
/// every DOM read/write goes through a native host function.
pub const JQUERY_SHIM_JS: &str = r#"
(function () {
  var g = globalThis;
  if (typeof g.__jawn_wrap !== 'function' || typeof g.__jawn_jquery_select !== 'function') return;
  var CAPS = { version: 'jawnos-native-1', max_animations: 32, max_queue: 16 };
  if (typeof g.__jawn_jquery_limits === 'function') {
    try {
      var loadedCaps = JSON.parse(String(g.__jawn_jquery_limits()));
      if (loadedCaps) CAPS = loadedCaps;
    } catch (error) {}
  }

  function trimText(text) {
    return String(text === null || text === undefined ? '' : text).replace(/^\s+|\s+$/g, '');
  }
  function isNode(value) {
    return !!value && value._id !== undefined && typeof value._id === 'number';
  }
  function isDocument(value) {
    return isNode(value) && value.nodeType === 9;
  }
  function idsJsonOf(nodes) {
    var parts = [];
    for (var i = 0; i < nodes.length; i++) {
      if (isNode(nodes[i])) parts.push(String(nodes[i]._id));
    }
    return '[' + parts.join(',') + ']';
  }
  function nodesFromIds(text) {
    var ids = JSON.parse(String(text || '[]'));
    var out = [];
    for (var i = 0; i < ids.length; i++) {
      var node = g.__jawn_wrap(Number(ids[i]));
      if (node) out.push(node);
    }
    return out;
  }
  function uniqueNodes(nodes) {
    var seen = Object.create(null);
    var out = [];
    for (var i = 0; i < nodes.length; i++) {
      var node = nodes[i];
      if (!isNode(node)) continue;
      if (seen[node._id]) continue;
      seen[node._id] = true;
      out.push(node);
    }
    return out;
  }
  function cssName(name) {
    var text = String(name);
    if (text.indexOf('--') === 0) return text;
    return text.replace(/[A-Z]/g, function (ch) { return '-' + ch.toLowerCase(); });
  }
  function dataAttrName(key) {
    return 'data-' + String(key).replace(/[A-Z]/g, function (ch) {
      return '-' + ch.toLowerCase();
    });
  }
  function parseDataValue(raw) {
    var text = String(raw);
    if (text === 'true') return true;
    if (text === 'false') return false;
    if (text === 'null') return null;
    if (text !== '' && !isNaN(Number(text))) return Number(text);
    if (text.charAt(0) === '{' || text.charAt(0) === '[') {
      try { return JSON.parse(text); } catch (error) { return text; }
    }
    return text;
  }

  // ----- jQuery selector extension pseudo-classes ---------------------
  function isNameChar(ch) {
    var code = ch.charCodeAt(0);
    return (code >= 48 && code <= 57) || (code >= 65 && code <= 90)
      || (code >= 97 && code <= 122) || ch === '-';
  }
  function tagOf(node) {
    return isNode(node) ? String(node.tagName || '').toLowerCase() : '';
  }
  function inputTypeOf(node) {
    var raw = '';
    if (typeof node.getAttribute === 'function') {
      var value = node.getAttribute('type');
      if (value !== null && value !== undefined) raw = String(value);
    }
    if (!raw && node.type) raw = String(node.type);
    return raw ? raw.toLowerCase() : 'text';
  }
  function nodeIsHidden(node) {
    if (!isNode(node)) return true;
    if (tagOf(node) === 'input' && inputTypeOf(node) === 'hidden') return true;
    if (typeof node.hasAttribute === 'function' && node.hasAttribute('hidden')) return true;
    var current = node;
    while (isNode(current)) {
      if (current.style && typeof current.style.getPropertyValue === 'function') {
        if (String(current.style.getPropertyValue('display') || '') === 'none') return true;
      }
      current = current.parentElement;
    }
    if (g.getComputedStyle) {
      try {
        var computed = g.getComputedStyle(node);
        if (computed && String(computed.display || '') === 'none') return true;
      } catch (error) {}
    }
    return false;
  }
  function nodeHasContent(node) {
    if (!isNode(node)) return false;
    if (node.children && node.children.length) return true;
    return String(node.textContent || '') !== '';
  }
  function optionValue(option) {
    if (!isNode(option)) return '';
    if (typeof option.getAttribute === 'function') {
      var raw = option.getAttribute('value');
      if (raw !== null && raw !== undefined) return String(raw);
    }
    if (option.value !== undefined && option.value !== null && option.value !== '') {
      return String(option.value);
    }
    return trimText(option.textContent || '');
  }
  function optionIsSelected(option) {
    if (!isNode(option)) return false;
    if (option.selected !== undefined) return !!option.selected;
    var select = option.parentElement;
    if (select && select.selectedValues && select.selectedValues.length) {
      var ov = optionValue(option);
      for (var i = 0; i < select.selectedValues.length; i++) {
        if (String(select.selectedValues[i]) === ov) return true;
      }
      return false;
    }
    return typeof option.hasAttribute === 'function' && option.hasAttribute('selected');
  }
  function jqExtensionMatches(node, name, arg) {
    if (!isNode(node)) return false;
    var tag = tagOf(node);
    var kind = tag === 'input' ? inputTypeOf(node) : '';
    if (name === 'visible') return !nodeIsHidden(node);
    if (name === 'hidden') return nodeIsHidden(node);
    if (name === 'header') {
      return tag === 'h1' || tag === 'h2' || tag === 'h3' || tag === 'h4' || tag === 'h5' || tag === 'h6';
    }
    if (name === 'input') return tag === 'input' || tag === 'textarea' || tag === 'select' || tag === 'button';
    if (name === 'button') {
      return tag === 'button' || (tag === 'input' && (kind === 'button' || kind === 'submit' || kind === 'reset'));
    }
    if (name === 'text') return tag === 'input' && kind === 'text';
    if (name === 'checkbox') return tag === 'input' && kind === 'checkbox';
    if (name === 'radio') return tag === 'input' && kind === 'radio';
    if (name === 'file') return tag === 'input' && kind === 'file';
    if (name === 'password') return tag === 'input' && kind === 'password';
    if (name === 'image') return tag === 'input' && kind === 'image';
    if (name === 'submit') return (tag === 'input' && kind === 'submit') || tag === 'button';
    if (name === 'reset') return (tag === 'input' && kind === 'reset') || (tag === 'button' && kind === 'reset');
    if (name === 'selected') return tag === 'option' && optionIsSelected(node);
    if (name === 'parent') return tag !== 'html' && nodeHasContent(node);
    if (name === 'animated') {
      var state = animations ? animations['n' + node._id] : null;
      return !!state && !state.done;
    }
    if (name === 'focus') {
      return !!(g.document && g.document.activeElement && g.document.activeElement._id === node._id);
    }
    if (name === 'contains') return String(node.textContent || '').indexOf(String(arg || '')) >= 0;
    return false;
  }
  var EXT_PSEUDOS = {
    visible: 1, hidden: 1, header: 1, input: 1, button: 1, text: 1, checkbox: 1,
    radio: 1, file: 1, password: 1, image: 1, submit: 1, reset: 1, selected: 1,
    parent: 1, animated: 1, focus: 1, contains: 1, scope: 1,
    first: 1, last: 1, eq: 1, gt: 1, lt: 1, even: 1, odd: 1
  };
  function splitTopLevel(text, delimiter) {
    var parts = [];
    var depth = 0;
    var bracket = 0;
    var quote = '';
    var start = 0;
    for (var i = 0; i < text.length; i++) {
      var ch = text.charAt(i);
      if (quote) {
        if (ch === '\\') { i++; continue; }
        if (ch === quote) quote = '';
        continue;
      }
      if (ch === '"' || ch === "'") { quote = ch; continue; }
      if (ch === '[') { bracket++; continue; }
      if (ch === ']') { if (bracket > 0) bracket--; continue; }
      if (ch === '(') { depth++; continue; }
      if (ch === ')') { if (depth > 0) depth--; continue; }
      if (depth === 0 && bracket === 0 && ch === delimiter) {
        parts.push(text.slice(start, i));
        start = i + 1;
      }
    }
    parts.push(text.slice(start));
    return parts;
  }
  function unquoteArg(text) {
    var value = trimText(text || '');
    var first = value.charAt(0);
    var last = value.charAt(value.length - 1);
    if (value.length >= 2 && (first === '"' || first === "'") && last === first) {
      return value.slice(1, value.length - 1);
    }
    return value;
  }
  function parseJQSelector(text) {
    var source = String(text || '');
    var base = '';
    var tokens = [];
    var i = 0;
    while (i < source.length) {
      var ch = source.charAt(i);
      if (ch === '[' || ch === '"' || ch === "'") {
        var closing = ch === '[' ? ']' : ch;
        base += ch;
        i++;
        while (i < source.length) {
          var c = source.charAt(i);
          base += c;
          i++;
          if (c === '\\' && i < source.length) { base += source.charAt(i); i++; continue; }
          if (c === closing) break;
        }
        continue;
      }
      if (ch === ':') {
        if (source.charAt(i + 1) === ':') { base += ch; i++; continue; }
        var start = i;
        i++;
        var name = '';
        while (i < source.length) {
          var nc = source.charAt(i);
          if (isNameChar(nc)) { name += nc; i++; } else break;
        }
        var arg = null;
        if (source.charAt(i) === '(') {
          var depth = 1;
          i++;
          var inner = '';
          while (i < source.length && depth > 0) {
            var pc = source.charAt(i);
            if (pc === '(') depth++;
            else if (pc === ')') { depth--; if (depth === 0) { i++; break; } }
            inner += pc;
            i++;
          }
          arg = inner;
        }
        var lname = name.toLowerCase();
        var isExt = !!EXT_PSEUDOS[lname];
        if (lname === 'not' && arg !== null && selectorHasJQExtension(arg)) isExt = true;
        if (isExt) {
          tokens.push({ name: lname, arg: arg });
        } else {
          base += source.slice(start, i);
        }
        continue;
      }
      base += ch;
      i++;
    }
    return { base: trimText(base), tokens: tokens };
  }
  function selectorHasJQExtension(text) {
    if (splitTopLevel(String(text || ''), ',').length > 1) return true;
    return parseJQSelector(text).tokens.length > 0;
  }
  function pushUniqueNode(out, node) {
    if (!isNode(node)) return;
    for (var i = 0; i < out.length; i++) if (out[i]._id === node._id) return;
    out.push(node);
  }
  function matchesBase(node, base) {
    var text = trimText(base || '');
    if (!text) return true;
    if (typeof node.matches === 'function') {
      try { return !!node.matches(text); } catch (error) { return false; }
    }
    return false;
  }
  function matchesJQ(node, selector, rootId) {
    if (!isNode(node)) return false;
    var groups = splitTopLevel(String(selector || ''), ',');
    for (var gi = 0; gi < groups.length; gi++) {
      var parsed = parseJQSelector(groups[gi]);
      var base = trimText(parsed.base);
      if (base === '*' && parsed.tokens.length) base = '';
      if (base && !matchesBase(node, base)) continue;
      var ok = true;
      for (var t = 0; t < parsed.tokens.length && ok; t++) {
        var token = parsed.tokens[t];
        if (token.name === 'scope') {
          if (rootId === undefined || node._id !== rootId) ok = false;
        } else if (token.name === 'not') {
          if (matchesJQ(node, String(token.arg || ''), rootId)) ok = false;
        } else if (token.name === 'first' || token.name === 'last' || token.name === 'eq'
            || token.name === 'gt' || token.name === 'lt' || token.name === 'even' || token.name === 'odd') {
          ok = false;
        } else if (!jqExtensionMatches(node, token.name, unquoteArg(token.arg))) {
          ok = false;
        }
      }
      if (ok) return true;
    }
    return false;
  }
  function applyJQToken(nodes, token, rootId) {
    var name = token.name;
    var arg = token.arg === null ? '' : unquoteArg(token.arg);
    var out = [];
    var i;
    if (name === 'first') return nodes.length ? [nodes[0]] : [];
    if (name === 'last') return nodes.length ? [nodes[nodes.length - 1]] : [];
    if (name === 'eq') {
      var at = parseInt(arg, 10);
      if (isNaN(at)) return [];
      if (at < 0) at = nodes.length + at;
      return at >= 0 && at < nodes.length ? [nodes[at]] : [];
    }
    if (name === 'even') { for (i = 0; i < nodes.length; i++) if (i % 2 === 0) out.push(nodes[i]); return out; }
    if (name === 'odd') { for (i = 0; i < nodes.length; i++) if (i % 2 === 1) out.push(nodes[i]); return out; }
    if (name === 'gt' || name === 'lt') {
      var bound = parseInt(arg, 10);
      if (isNaN(bound)) return [];
      if (bound < 0) bound = nodes.length + bound;
      for (i = 0; i < nodes.length; i++) {
        if ((name === 'gt' && i > bound) || (name === 'lt' && i < bound)) out.push(nodes[i]);
      }
      return out;
    }
    if (name === 'not') {
      for (i = 0; i < nodes.length; i++) {
        if (!matchesJQ(nodes[i], String(token.arg || ''), rootId)) out.push(nodes[i]);
      }
      return out;
    }
    for (i = 0; i < nodes.length; i++) {
      if (name === 'scope') {
        if (rootId !== undefined && nodes[i]._id === rootId) out.push(nodes[i]);
      } else if (jqExtensionMatches(nodes[i], name, arg)) {
        out.push(nodes[i]);
      }
    }
    return out;
  }
  function jqSelect(rootId, selector) {
    var groups = splitTopLevel(String(selector || ''), ',');
    var out = [];
    for (var gi = 0; gi < groups.length; gi++) {
      var parsed = parseJQSelector(groups[gi]);
      var base = trimText(parsed.base);
      var needsBase = !!base && base !== '*';
      var matched = nodesFromIds(g.__jawn_jquery_select(rootId, needsBase ? base : '*'));
      var hasScope = false;
      for (var s = 0; s < parsed.tokens.length; s++) if (parsed.tokens[s].name === 'scope') hasScope = true;
      if (hasScope && rootId !== undefined && rootId >= 0) {
        var rootNode = g.__jawn_wrap(rootId);
        if (isNode(rootNode) && (!needsBase || matchesBase(rootNode, base))) {
          var already = false;
          for (var m = 0; m < matched.length; m++) if (matched[m]._id === rootNode._id) already = true;
          if (!already) matched.unshift(rootNode);
        }
      }
      for (var t = 0; t < parsed.tokens.length; t++) {
        matched = applyJQToken(matched, parsed.tokens[t], rootId);
      }
      for (var k = 0; k < matched.length; k++) pushUniqueNode(out, matched[k]);
    }
    return out;
  }
  function jqFilterNodes(nodes, selector, rootId) {
    var groups = splitTopLevel(String(selector || ''), ',');
    var out = [];
    for (var gi = 0; gi < groups.length; gi++) {
      var parsed = parseJQSelector(groups[gi]);
      var base = trimText(parsed.base);
      var matched;
      if (base && base !== '*') {
        matched = nodesFromIds(g.__jawn_jquery_filter(idsJsonOf(nodes), base));
      } else {
        matched = nodes.slice();
      }
      for (var t = 0; t < parsed.tokens.length; t++) {
        matched = applyJQToken(matched, parsed.tokens[t], rootId);
      }
      for (var k = 0; k < matched.length; k++) pushUniqueNode(out, matched[k]);
    }
    return out;
  }

  var dataStore = Object.create(null);
  var eventStore = Object.create(null);
  // One DOM listener per (node, event type) runs all of its jQuery entries
  // (job 00001138): a page with ~2k delegated handlers used to register ~2k
  // separate DOM listeners and make one closest host call per handler.
  var eventGroupStore = Object.create(null);
  var readyQueue = [];
  var readyFired = false;
  var readyHolds = 0;
  var readySeen = false;

  function dataFor(node) {
    var key = 'n' + node._id;
    var store = dataStore[key];
    if (!store) {
      store = node[jQuery.expando];
      if (!store || typeof store !== 'object') store = Object.create(null);
      dataStore[key] = store;
    }
    if (node[jQuery.expando] !== store) {
      try { node[jQuery.expando] = store; } catch (error) {}
    }
    return store;
  }
  function cleanNodeData(node, recurse) {
    if (!isNode(node)) return;
    dataStore['n' + node._id] = Object.create(null);
    try { node[jQuery.expando] = undefined; } catch (error) {}
    if (recurse) {
      var kids = node.children || [];
      for (var i = 0; i < kids.length; i++) cleanNodeData(kids[i], true);
    }
  }
  function readyException(error) {
    if (typeof setTimeout === 'function') {
      setTimeout(function () { throw error; });
    } else {
      throw error;
    }
  }
  function invokeReady(fn) {
    try {
      fn.call(g.document, jQuery);
    } catch (error) {
      if (jQuery.readyException) jQuery.readyException(error);
      else readyException(error);
    }
  }
  function readyFlush() {
    readySeen = true;
    if (readyFired || readyHolds > 0) return;
    readyFired = true;
    var queue = readyQueue;
    readyQueue = [];
    for (var i = 0; i < queue.length; i++) {
      invokeReady(queue[i]);
    }
  }
  function ready(fn) {
    if (typeof fn === 'function') {
      if (readyFired) invokeReady(fn);
      else readyQueue.push(fn);
    }
    return jQuery(g.document);
  }
  if (g.document && typeof g.document.addEventListener === 'function') {
    g.document.addEventListener('DOMContentLoaded', readyFlush, false);
  }

  function JQ(nodes, prev) {
    this.length = 0;
    if (nodes) {
      for (var i = 0; i < nodes.length; i++) {
        if (nodes[i] !== null && nodes[i] !== undefined) this[this.length++] = nodes[i];
      }
    }
    this._prev = prev || null;
    this.prevObject = this._prev;
  }
  function make(nodes, prev) {
    return new JQ(nodes, prev);
  }
  function fromIds(text, prev) {
    return make(nodesFromIds(text), prev);
  }
  function rootIdOf(context) {
    if (!context) return -1;
    if (context instanceof JQ) return context.length ? context[0]._id : -1;
    if (isNode(context)) return context._id;
    return -1;
  }
  function toNodes(content) {
    if (content === null || content === undefined) return [];
    if (content instanceof JQ) return content.toArray();
    if (isNode(content)) return [content];
    if (typeof content === 'string') {
      if (trimText(content).charAt(0) === '<') {
        var box = g.document.createElement('div');
        box.innerHTML = content;
        return box.children.slice();
      }
      return [g.document.createTextNode(content)];
    }
    if (typeof content.length === 'number' && typeof content !== 'string') {
      var out = [];
      for (var i = 0; i < content.length; i++) {
        var items = toNodes(content[i]);
        for (var j = 0; j < items.length; j++) out.push(items[j]);
      }
      return out;
    }
    return [];
  }
  function eachNode(collection, fn) {
    for (var i = 0; i < collection.length; i++) {
      if (isNode(collection[i])) fn(collection[i], i);
    }
  }

  function jQuery(selector, context) {
    if (selector === null || selector === undefined || selector === '') return make([]);
    if (selector instanceof JQ) return selector;
    if (typeof selector === 'function') return ready(selector);
    if (typeof selector === 'string') {
      var text = trimText(selector);
      if (text.charAt(0) === '<') return make(toNodes(text));
      if (selectorHasJQExtension(text)) return make(jqSelect(rootIdOf(context), text));
      var ids = g.__jawn_jquery_select(rootIdOf(context), text);
      return fromIds(ids);
    }
    if (isNode(selector)) return make([selector]);
    if (typeof selector.length === 'number' && typeof selector !== 'string') {
      var out = [];
      for (var i = 0; i < selector.length; i++) out.push(selector[i]);
      return make(out);
    }
    return make([selector]);
  }

  jQuery.fn = JQ.prototype;
  JQ.prototype.ready = function (fn) {
    if (typeof fn === 'function') ready(fn);
    return this;
  };
  jQuery.prototype.jquery = 'jawnos-native-1';
  jQuery.version = 'jawnos-native-1';
  jQuery.support = {
    ajax: true,
    checkClone: true,
    checkOn: true,
    clearCloneStyle: true,
    cors: true,
    createHTMLDocument: true,
    noCloneChecked: true,
    optSelected: true,
    radioValue: true,
    tbody: true
  };
  jQuery.cssHooks = {};
  jQuery.cssNumber = {
    animationIterationCount: true, columnCount: true, fillOpacity: true,
    flexGrow: true, flexShrink: true, fontWeight: true, gridArea: true,
    gridColumn: true, gridColumnEnd: true, gridColumnStart: true,
    gridRow: true, gridRowEnd: true, gridRowStart: true, lineHeight: true,
    opacity: true, order: true, orphans: true, widows: true, zIndex: true,
    zoom: true
  };
  jQuery.propHooks = {};
  jQuery.fx = {
    off: false,
    speeds: { slow: 600, fast: 200, _default: 400 },
    step: {}
  };
  jQuery.easing = {
    linear: function (p) { return p; },
    swing: function (p) { return 0.5 - Math.cos(p * Math.PI) / 2; }
  };
  // jQuery UI's widget/effects code (the real Manager layout loads
  // jquery-ui.js) calls $.speed and registers easings on $.easing
  // (job 00001206: both were missing on the native core).
  jQuery.speed = function (speed, easing, fn) {
    var opt;
    if (speed && typeof speed === 'object') {
      opt = jQuery.extend({}, speed);
    } else {
      opt = {
        complete: fn || (!fn && typeof easing === 'function' ? easing : undefined) ||
          (typeof speed === 'function' ? speed : undefined),
        duration: speed,
        easing: (fn && easing) || (easing && typeof easing !== 'function' ? easing : undefined)
      };
    }
    if (jQuery.fx && jQuery.fx.off) {
      opt.duration = 0;
    } else if (typeof opt.duration !== 'number') {
      var speeds = (jQuery.fx && jQuery.fx.speeds) || {};
      if (opt.duration !== undefined && opt.duration !== null && speeds[opt.duration] !== undefined) {
        opt.duration = Number(speeds[opt.duration]);
      } else {
        opt.duration = Number(speeds._default !== undefined ? speeds._default : 400);
      }
    }
    if (opt.queue === undefined || opt.queue === null || opt.queue === true) opt.queue = 'fx';
    opt.old = opt.complete;
    opt.complete = function () {
      if (typeof opt.old === 'function') opt.old.call(this);
      if (opt.queue) {
        var jq = jQuery(this);
        if (jq && typeof jq.dequeue === 'function') jq.dequeue(opt.queue);
      }
    };
    return opt;
  };
  jQuery.expr = { pseudos: {}, filters: {}, find: {}, cacheLength: 50 };
  jQuery.holdReady = function (hold) {
    if (hold) {
      readyHolds++;
    } else if (readyHolds > 0) {
      readyHolds--;
      if (readyHolds === 0 && readySeen) readyFlush();
    }
  };
  jQuery.readyException = readyException;

  jQuery.each = function (obj, fn) {
    if (!obj) return obj;
    if (typeof obj.length === 'number' && typeof obj !== 'function') {
      for (var i = 0; i < obj.length; i++) {
        if (fn.call(obj[i], i, obj[i]) === false) break;
      }
    } else {
      var keys = Object.keys(obj);
      for (var j = 0; j < keys.length; j++) {
        var key = keys[j];
        if (fn.call(obj[key], key, obj[key]) === false) break;
      }
    }
    return obj;
  };
  jQuery.map = function (items, fn) {
    var out = [];
    if (!items) return out;
    for (var i = 0; i < items.length; i++) {
      var value = fn(items[i], i);
      if (value === null || value === undefined) continue;
      if (typeof value.length === 'number' && typeof value !== 'string') {
        for (var j = 0; j < value.length; j++) out.push(value[j]);
      } else {
        out.push(value);
      }
    }
    return out;
  };
  jQuery.grep = function (items, fn, invert) {
    var out = [];
    if (!items) return out;
    for (var i = 0; i < items.length; i++) {
      var keep = !!fn(items[i], i);
      if (invert ? !keep : keep) out.push(items[i]);
    }
    return out;
  };
  var plainHasOwn = Object.prototype.hasOwnProperty;
  var plainToString = Object.prototype.toString;
  var plainFnToString = Function.prototype.toString;
  var plainObjectCtorString = plainFnToString.call(Object);
  function isPlainObjectValue(value) {
    if (!value || typeof value !== 'object' || isNode(value)) return false;
    if (plainToString.call(value) !== '[object Object]') return false;
    if (jQuery.isArray(value)) return false;
    if (typeof Date !== 'undefined' && value instanceof Date) return false;
    if (typeof RegExp !== 'undefined' && value instanceof RegExp) return false;
    // jQuery's exact predicate (job 00000483 in jawnjs, job 00001206 in the
    // native shim): an object literal is plain, the window and class
    // instances are not. Without the prototype check jQuery UI's
    // widget.extend deep-cloned `position.of = window` and recursed through
    // window.window until the call stack overflowed the page thread.
    var proto = Object.getPrototypeOf(value);
    if (!proto) return true;
    var ctor = plainHasOwn.call(proto, 'constructor') && proto.constructor;
    return typeof ctor === 'function' && plainFnToString.call(ctor) === plainObjectCtorString;
  }
  function extendInto(deep, target, sources) {
    for (var s = 0; s < sources.length; s++) {
      var source = sources[s];
      if (!source || (typeof source !== 'object' && typeof source !== 'function')) continue;
      var keys = Object.keys(source);
      for (var k = 0; k < keys.length; k++) {
        var key = keys[k];
        if (key === '__proto__' || key === 'constructor' || key === 'prototype') continue;
        var copy = source[key];
        if (deep && copy && (isPlainObjectValue(copy) || jQuery.isArray(copy))) {
          var clone;
          if (jQuery.isArray(copy)) {
            clone = (target[key] && jQuery.isArray(target[key])) ? target[key] : [];
          } else {
            clone = isPlainObjectValue(target[key]) ? target[key] : {};
          }
          target[key] = extendInto(true, clone, [copy]);
        } else if (copy !== undefined) {
          target[key] = copy;
        }
      }
    }
    return target;
  }
  function definedValues(a, b, c, d, e) {
    var list = [a, b, c, d, e];
    var out = [];
    for (var i = 0; i < list.length; i++) if (list[i] !== undefined) out.push(list[i]);
    return out;
  }
  jQuery.extend = function (a, b, c, d, e, f) {
    var deep = false;
    var target = a;
    var rest;
    if (typeof target === 'boolean') {
      deep = target;
      target = b;
      rest = definedValues(c, d, e, f);
      if (!rest.length) {
        target = this;
        rest = definedValues(b);
      }
    } else {
      rest = definedValues(b, c, d, e, f);
      if (!rest.length) {
        target = this;
        rest = definedValues(a);
      }
    }
    if (!target || (typeof target !== 'object' && typeof target !== 'function')) target = {};
    return extendInto(deep, target, rest);
  };
  jQuery.trim = trimText;
  jQuery.isArray = function (value) {
    return typeof Array.isArray === 'function' ? Array.isArray(value) : (value instanceof Array);
  };
  jQuery.isFunction = function (value) { return typeof value === 'function'; };
  jQuery.isPlainObject = function (value) { return isPlainObjectValue(value); };
  jQuery.contains = function (parent, child) {
    var p = parent instanceof JQ ? parent[0] : parent;
    var c = child instanceof JQ ? child[0] : child;
    if (!isNode(p) || !isNode(c)) return false;
    return !!g.__jawn_jquery_contains(p._id, c._id);
  };
  jQuery.noConflict = function () { return jQuery; };
  jQuery.parseHTML = function (text, context, keepScripts) {
    var box = context && isNode(context) ? context : g.document.createElement('div');
    box.innerHTML = String(text || '');
    var nodes = box.children.slice();
    if (!keepScripts) {
      var kept = [];
      for (var i = 0; i < nodes.length; i++) {
        if (tagOf(nodes[i]) !== 'script') kept.push(nodes[i]);
      }
      return kept;
    }
    return nodes;
  };
  jQuery.proxy = function (fn, context) {
    if (typeof fn !== 'function') return undefined;
    return function (a, b, c, d) { return fn.call(context, a, b, c, d); };
  };
  jQuery.noop = function () {};
  jQuery.now = function () {
    if (typeof Date !== 'undefined' && Date && typeof Date.now === 'function') return Date.now();
    if (typeof Date !== 'undefined' && Date) {
      try { return new Date().getTime(); } catch (error) {}
    }
    return 1;
  };
  jQuery.type = function (value) {
    if (value === null) return 'null';
    if (value === undefined) return 'undefined';
    if (jQuery.isArray(value)) return 'array';
    if (typeof Date !== 'undefined' && value instanceof Date) return 'date';
    if (typeof RegExp !== 'undefined' && value instanceof RegExp) return 'regexp';
    return typeof value;
  };
  jQuery.isNumeric = function (value) {
    var kind = jQuery.type(value);
    return (kind === 'number' || kind === 'string') && !isNaN(value - parseFloat(value));
  };
  jQuery.isWindow = function (value) {
    return !!value && value === value.window;
  };
  jQuery.isEmptyObject = function (value) {
    if (!value || typeof value !== 'object') return true;
    return Object.keys(value).length === 0;
  };
  jQuery.isXMLDoc = function () { return false; };
  jQuery.inArray = function (elem, arr, i) {
    if (!arr) return -1;
    var from = i === undefined ? 0 : Number(i);
    if (from < 0) from += arr.length;
    for (var k = from < 0 ? 0 : from; k < arr.length; k++) {
      if (arr[k] === elem) return k;
    }
    return -1;
  };
  jQuery.merge = function (first, second) {
    var out = [];
    var i;
    if (first) for (i = 0; i < first.length; i++) out.push(first[i]);
    if (second) for (i = 0; i < second.length; i++) out.push(second[i]);
    return out;
  };
  jQuery.makeArray = function (arr) {
    if (!arr) return [];
    if (jQuery.isArray(arr)) return arr.slice();
    if (arr instanceof JQ) return arr.toArray();
    if (isNode(arr) || typeof arr === 'string') return [arr];
    if (typeof arr.length === 'number' && arr !== g) {
      var out = [];
      for (var i = 0; i < arr.length; i++) out.push(arr[i]);
      return out;
    }
    return [arr];
  };
  jQuery.uniqueSort = jQuery.unique = function (arr) {
    var out = [];
    if (!arr) return out;
    for (var i = 0; i < arr.length; i++) {
      if (isNode(arr[i])) pushUniqueNode(out, arr[i]);
      else if (jQuery.inArray(arr[i], out) < 0) out.push(arr[i]);
    }
    return out;
  };
  jQuery.camelCase = function (text) {
    return String(text === null || text === undefined ? '' : text).replace(/-([a-z])/g, function (match) {
      return match.charAt(1).toUpperCase();
    });
  };
  jQuery.nodeName = function (node, name) {
    return !!node && typeof node === 'object'
      && String(node.nodeName || '').toLowerCase() === String(name || '').toLowerCase();
  };
  jQuery.escapeSelector = function (text) {
    var source = String(text === null || text === undefined ? '' : text);
    var special = ' #!"$%&\'()*+,./:;<=>?@[\\\\]^`{|}~';
    var out = '';
    for (var i = 0; i < source.length; i++) {
      var ch = source.charAt(i);
      var code = ch.charCodeAt(0);
      if (code === 0) out += '\uFFFD';
      else if ((code >= 1 && code <= 31) || code === 127
          || (i === 0 && code >= 48 && code <= 57)
          || (i === 1 && code >= 48 && code <= 57 && source.charCodeAt(0) === 45)
          || special.indexOf(ch) >= 0) {
        out += '\\' + ch;
      } else out += ch;
    }
    return out;
  };
  jQuery.parseJSON = function (text) { return JSON.parse(String(text)); };
  jQuery.Event = function (src, props) {
    if (!(this instanceof jQuery.Event)) return new jQuery.Event(src, props);
    if (src && src.type) {
      this.originalEvent = src;
      this.type = src.type;
    } else {
      this.type = String(src || '');
    }
    this.timeStamp = jQuery.now();
    if (props && typeof props === 'object') {
      var keys = Object.keys(props);
      for (var i = 0; i < keys.length; i++) this[keys[i]] = props[keys[i]];
    }
  };
  function returnTrue() { return true; }
  function returnFalse() { return false; }
  jQuery.Event.prototype = {
    constructor: jQuery.Event,
    isDefaultPrevented: returnFalse,
    isPropagationStopped: returnFalse,
    isImmediatePropagationStopped: returnFalse,
    preventDefault: function () { this.isDefaultPrevented = returnTrue; },
    stopPropagation: function () { this.isPropagationStopped = returnTrue; },
    stopImmediatePropagation: function () {
      this.isImmediatePropagationStopped = returnTrue;
      this.stopPropagation();
    }
  };
  jQuery.fn.extend = jQuery.extend;
  jQuery.expando = 'jQuery' + 'jawnosnative';
  jQuery.data = function (node, key, value) {
    if (node instanceof JQ) node = node[0];
    if (!isNode(node)) return undefined;
    if (key === undefined) return jQuery(node).data();
    if (typeof key === 'object' && key !== null) { jQuery(node).data(key); return undefined; }
    if (value === undefined) return jQuery(node).data(key);
    jQuery(node).data(key, value);
    return value;
  };
  jQuery.removeData = function (node, key) { jQuery(node).removeData(key); };
  jQuery.hasData = function (node) {
    if (node instanceof JQ) node = node[0];
    if (!isNode(node)) return false;
    var store = dataStore['n' + node._id];
    if (store && Object.keys(store).length) return true;
    var expando = node[jQuery.expando];
    return !!(expando && typeof expando === 'object' && Object.keys(expando).length);
  };

  JQ.prototype.get = function (index) {
    if (index === undefined) return this.toArray();
    var at = Number(index);
    if (at < 0) at = this.length + at;
    return at >= 0 && at < this.length ? this[at] : undefined;
  };
  JQ.prototype.toArray = function () {
    var out = [];
    for (var i = 0; i < this.length; i++) out.push(this[i]);
    return out;
  };
  JQ.prototype.eq = function (index) {
    var node = this.get(index);
    return make(node === undefined ? [] : [node], this);
  };
  JQ.prototype.first = function () { return this.eq(0); };
  JQ.prototype.last = function () { return this.eq(-1); };
  JQ.prototype.slice = function (start, end) {
    var len = this.length;
    var s = start === undefined ? 0 : Number(start);
    if (s < 0) s = len + s < 0 ? 0 : len + s;
    var e = end === undefined ? len : Number(end);
    if (e < 0) e = len + e < 0 ? 0 : len + e;
    if (e > len) e = len;
    var out = [];
    for (var i = s; i < e; i++) if (i >= 0 && i < len) out.push(this[i]);
    return make(out, this);
  };
  JQ.prototype.each = function (fn) {
    for (var i = 0; i < this.length; i++) {
      if (fn.call(this[i], i, this[i]) === false) break;
    }
    return this;
  };
  JQ.prototype.map = function (fn) {
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var value = fn.call(this[i], i, this[i]);
      if (value === null || value === undefined) continue;
      if (jQuery.isArray(value)) {
        for (var j = 0; j < value.length; j++) out.push(value[j]);
      } else out.push(value);
    }
    return make(out, this);
  };
  JQ.prototype.end = function () { return this._prev || make([]); };
  JQ.prototype.pushStack = function (elems) {
    var nodes;
    if (elems instanceof JQ) nodes = elems.toArray();
    else if (typeof elems === 'string') nodes = jQuery(elems).toArray();
    else nodes = toNodes(elems);
    return make(nodes, this);
  };
  JQ.prototype.addBack = function (selector) {
    var prev = this._prev;
    if (!prev) return make(this.toArray(), this);
    return (selector ? prev.filter(selector) : prev).add(this.toArray());
  };
  JQ.prototype.add = function (selector, context) {
    var extra = selector instanceof JQ ? selector.toArray() : toNodes(selector);
    if (typeof selector === 'string' && trimText(selector).charAt(0) !== '<') {
      extra = jQuery(selector, context).toArray();
    }
    var merged = [];
    for (var i = 0; i < this.length; i++) merged.push(this[i]);
    for (var j = 0; j < extra.length; j++) merged.push(extra[j]);
    return make(uniqueNodes(merged), this);
  };
  JQ.prototype.index = function (selector) {
    if (selector === undefined) {
      var node = this[0];
      if (!isNode(node) || !node.parentElement) return -1;
      var siblings = node.parentElement.children;
      for (var i = 0; i < siblings.length; i++) {
        if (siblings[i]._id === node._id) return i;
      }
      return -1;
    }
    if (typeof selector === 'string') return make(this.toArray()).index(selector);
    var target = selector instanceof JQ ? selector[0] : selector;
    if (!isNode(target)) return -1;
    for (var j = 0; j < this.length; j++) {
      if (this[j]._id === target._id) return j;
    }
    return -1;
  };

  JQ.prototype.find = function (selector) {
    if (isNode(selector)) {
      var wanted = selector;
      return this.filter(function () {
        return !!g.__jawn_jquery_contains(this._id, wanted._id);
      });
    }
    var text = String(selector);
    var extended = selectorHasJQExtension(text);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var found = extended
        ? jqSelect(this[i]._id, text)
        : nodesFromIds(g.__jawn_jquery_select(this[i]._id, text));
      for (var j = 0; j < found.length; j++) out.push(found[j]);
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.children = function (selector) {
    var text = selector === undefined ? '' : String(selector);
    if (text && selectorHasJQExtension(text)) {
      var all = nodesFromIds(g.__jawn_jquery_children(idsJsonOf(this.toArray()), ''));
      return make(jqFilterNodes(all, text), this);
    }
    var found = nodesFromIds(g.__jawn_jquery_children(idsJsonOf(this.toArray()), text));
    return make(found, this);
  };
  JQ.prototype.parent = function (selector) {
    var text = selector === undefined ? '' : String(selector);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var parent = this[i].parentElement;
      if (parent && (!text || matchesJQ(parent, text))) out.push(parent);
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.parents = function (selector) {
    var text = selector === undefined ? '' : String(selector);
    if (!text || !selectorHasJQExtension(text)) {
      var found = nodesFromIds(g.__jawn_jquery_parents(idsJsonOf(this.toArray()), text));
      return make(found, this);
    }
    var all = nodesFromIds(g.__jawn_jquery_parents(idsJsonOf(this.toArray()), ''));
    return make(jqFilterNodes(all, text), this);
  };
  JQ.prototype.parentsUntil = function (until, selector) {
    var stopNode = isNode(until) ? until : null;
    var stopText = typeof until === 'string' ? until : '';
    var filterText = selector === undefined ? '' : String(selector);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var current = isNode(this[i]) ? this[i].parentElement : null;
      while (isNode(current)) {
        if (stopNode && current._id === stopNode._id) break;
        if (stopText && matchesJQ(current, stopText)) break;
        if (!filterText || matchesJQ(current, filterText)) pushUniqueNode(out, current);
        current = current.parentElement;
      }
    }
    return make(out, this);
  };
  JQ.prototype.closest = function (selector) {
    if (isNode(selector)) {
      var target = selector;
      var outT = [];
      for (var a = 0; a < this.length; a++) {
        var curT = this[a];
        while (isNode(curT)) {
          if (curT._id === target._id) { outT.push(curT); break; }
          curT = curT.parentElement;
        }
      }
      return make(uniqueNodes(outT), this);
    }
    var text = String(selector);
    if (!selectorHasJQExtension(text)) {
      var found = nodesFromIds(g.__jawn_jquery_closest(idsJsonOf(this.toArray()), text));
      return make(found, this);
    }
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      while (isNode(node)) {
        if (matchesJQ(node, text)) { pushUniqueNode(out, node); break; }
        node = node.parentElement;
      }
    }
    return make(out, this);
  };
  JQ.prototype.siblings = function (selector) {
    var text = selector === undefined ? '' : String(selector);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      for (var j = 0; j < kids.length; j++) {
        if (kids[j]._id === node._id) continue;
        if (!text || matchesJQ(kids[j], text)) out.push(kids[j]);
      }
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.next = function (selector) {
    var text = selector === undefined ? '' : String(selector);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      for (var j = 0; j < kids.length - 1; j++) {
        if (kids[j]._id === node._id) {
          if (!text || matchesJQ(kids[j + 1], text)) out.push(kids[j + 1]);
          break;
        }
      }
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.prev = function (selector) {
    var text = selector === undefined ? '' : String(selector);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      for (var j = 1; j < kids.length; j++) {
        if (kids[j]._id === node._id) {
          if (!text || matchesJQ(kids[j - 1], text)) out.push(kids[j - 1]);
          break;
        }
      }
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.nextAll = function (selector) {
    var text = selector === undefined ? '' : String(selector);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      for (var j = 0; j < kids.length; j++) {
        if (kids[j]._id === node._id) {
          for (var k = j + 1; k < kids.length; k++) {
            if (!text || matchesJQ(kids[k], text)) out.push(kids[k]);
          }
          break;
        }
      }
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.prevAll = function (selector) {
    var text = selector === undefined ? '' : String(selector);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      for (var j = 0; j < kids.length; j++) {
        if (kids[j]._id === node._id) {
          for (var k = j - 1; k >= 0; k--) {
            if (!text || matchesJQ(kids[k], text)) out.push(kids[k]);
          }
          break;
        }
      }
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.nextUntil = function (until, selector) {
    var stopNode = isNode(until) ? until : null;
    var stopText = typeof until === 'string' ? until : '';
    var filterText = selector === undefined ? '' : String(selector);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      var started = false;
      for (var j = 0; j < kids.length; j++) {
        if (!started) { if (kids[j]._id === node._id) started = true; continue; }
        if (stopNode && kids[j]._id === stopNode._id) break;
        if (stopText && matchesJQ(kids[j], stopText)) break;
        if (!filterText || matchesJQ(kids[j], filterText)) pushUniqueNode(out, kids[j]);
      }
    }
    return make(out, this);
  };
  JQ.prototype.prevUntil = function (until, selector) {
    var stopNode = isNode(until) ? until : null;
    var stopText = typeof until === 'string' ? until : '';
    var filterText = selector === undefined ? '' : String(selector);
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      for (var j = kids.length - 1; j >= 0; j--) {
        if (kids[j]._id !== node._id) continue;
        for (var k = j - 1; k >= 0; k--) {
          if (stopNode && kids[k]._id === stopNode._id) break;
          if (stopText && matchesJQ(kids[k], stopText)) break;
          if (!filterText || matchesJQ(kids[k], filterText)) pushUniqueNode(out, kids[k]);
        }
        break;
      }
    }
    return make(out, this);
  };
  JQ.prototype.contents = function () {
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node)) continue;
      var kids = node.childNodes || [];
      for (var j = 0; j < kids.length; j++) out.push(kids[j]);
    }
    return make(out, this);
  };
  JQ.prototype.filter = function (selector) {
    if (typeof selector === 'function') {
      var picked = [];
      for (var i = 0; i < this.length; i++) {
        if (selector.call(this[i], i, this[i])) picked.push(this[i]);
      }
      return make(picked, this);
    }
    if (isNode(selector)) {
      var wanted = selector._id;
      return make(this.toArray().filter(function (node) { return node._id === wanted; }), this);
    }
    if (jQuery.isArray(selector)) {
      var idSet = [];
      for (var a = 0; a < selector.length; a++) {
        idSet.push(isNode(selector[a]) ? selector[a]._id : String(selector[a]));
      }
      var byList = [];
      for (var b = 0; b < this.length; b++) {
        var keep = false;
        var needle = this[b]._id;
        for (var c = 0; c < idSet.length; c++) if (idSet[c] === needle) { keep = true; break; }
        if (keep) byList.push(this[b]);
      }
      return make(byList, this);
    }
    var text = String(selector);
    if (selectorHasJQExtension(text)) return make(jqFilterNodes(this.toArray(), text), this);
    var ids = g.__jawn_jquery_filter(idsJsonOf(this.toArray()), text);
    return fromIds(ids, this);
  };
  JQ.prototype.not = function (selector) {
    if (typeof selector === 'function') {
      var picked = [];
      for (var i = 0; i < this.length; i++) {
        if (!selector.call(this[i], i, this[i])) picked.push(this[i]);
      }
      return make(picked, this);
    }
    var text = typeof selector === 'string' ? selector : '';
    if (text && selectorHasJQExtension(text)) {
      var excluded = jqFilterNodes(this.toArray(), text);
      var outExt = [];
      for (var a = 0; a < this.length; a++) {
        var skip = false;
        for (var b = 0; b < excluded.length; b++) if (excluded[b]._id === this[a]._id) skip = true;
        if (!skip) outExt.push(this[a]);
      }
      return make(outExt, this);
    }
    var keep = make(this.toArray()).filter(selector);
    var out = [];
    for (var j = 0; j < this.length; j++) {
      var found = false;
      for (var k = 0; k < keep.length; k++) {
        if (keep[k]._id === this[j]._id) { found = true; break; }
      }
      if (!found) out.push(this[j]);
    }
    return make(out, this);
  };
  JQ.prototype.is = function (selector) {
    if (typeof selector === 'function') {
      for (var i = 0; i < this.length; i++) {
        if (selector.call(this[i], i, this[i])) return true;
      }
      return false;
    }
    if (isNode(selector)) {
      for (var j = 0; j < this.length; j++) if (this[j]._id === selector._id) return true;
      return false;
    }
    if (jQuery.isArray(selector)) {
      for (var a = 0; a < selector.length; a++) {
        if (this.is(selector[a])) return true;
      }
      return false;
    }
    var text = String(selector);
    if (selectorHasJQExtension(text)) {
      for (var k = 0; k < this.length; k++) if (matchesJQ(this[k], text)) return true;
      return false;
    }
    return !!g.__jawn_jquery_matches_any(idsJsonOf(this.toArray()), text);
  };
  JQ.prototype.has = function (selector) {
    var out = [];
    var target = isNode(selector) ? selector : null;
    var text = target ? '' : (typeof selector === 'string' ? selector : '');
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var found = false;
      if (target) {
        found = !!g.__jawn_jquery_contains(this[i]._id, target._id);
      } else if (text) {
        found = jqSelect(this[i]._id, text).length > 0;
      }
      if (found) out.push(this[i]);
    }
    return make(out, this);
  };

  var BOOLEAN_ATTRS = {
    checked: 1, selected: 1, async: 1, autofocus: 1, autoplay: 1, controls: 1, defer: 1,
    disabled: 1, hidden: 1, ismap: 1, loop: 1, multiple: 1, open: 1, readonly: 1,
    required: 1, scoped: 1
  };
  JQ.prototype.attr = function (name, value) {
    if (name === undefined) return undefined;
    if (typeof name === 'object') {
      var keys = Object.keys(name);
      for (var k = 0; k < keys.length; k++) this.attr(keys[k], name[keys[k]]);
      return this;
    }
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      var current = node.getAttribute(String(name));
      return current === null ? undefined : current;
    }
    var key = String(name);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var next = value;
      if (typeof value === 'function') next = value.call(this[i], i, this[i].getAttribute(key));
      if (next === null || next === undefined || (next === false && BOOLEAN_ATTRS[key.toLowerCase()])) {
        this[i].removeAttribute(key);
      } else {
        var text = (next === true && BOOLEAN_ATTRS[key.toLowerCase()]) ? key : String(next);
        this[i].setAttribute(key, text);
      }
    }
    return this;
  };
  JQ.prototype.removeAttr = function (name) {
    var names = String(name).split(/\s+/);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = 0; j < names.length; j++) {
        if (names[j]) this[i].removeAttribute(names[j]);
      }
    }
    return this;
  };
  JQ.prototype.prop = function (name, value) {
    if (name === undefined) return undefined;
    if (typeof name === 'object') {
      var keys = Object.keys(name);
      for (var k = 0; k < keys.length; k++) this.prop(keys[k], name[keys[k]]);
      return this;
    }
    var hook = jQuery.propHooks ? jQuery.propHooks[name] : null;
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      if (hook && typeof hook.get === 'function') {
        var hooked = hook.get(node);
        if (hooked !== undefined) return hooked;
      }
      return node[name];
    }
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var next = value;
      if (typeof value === 'function') next = value.call(this[i], i, this[i][name]);
      if (hook && typeof hook.set === 'function') {
        hook.set(this[i], next, name);
        continue;
      }
      this[i][name] = next;
    }
    return this;
  };
  JQ.prototype.removeProp = function (name) {
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i])) {
        try { delete this[i][name]; } catch (error) {}
      }
    }
    return this;
  };
  JQ.prototype.addClass = function (names) {
    var list = String(names === undefined ? '' : names).split(/\s+/);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = 0; j < list.length; j++) {
        if (list[j]) this[i].classList.add(list[j]);
      }
    }
    return this;
  };
  JQ.prototype.removeClass = function (names) {
    if (names === undefined) {
      for (var i = 0; i < this.length; i++) {
        if (isNode(this[i])) this[i].classList.value = '';
      }
      return this;
    }
    var list = String(names).split(/\s+/);
    for (var k = 0; k < this.length; k++) {
      if (!isNode(this[k])) continue;
      for (var j = 0; j < list.length; j++) {
        if (list[j]) this[k].classList.remove(list[j]);
      }
    }
    return this;
  };
  JQ.prototype.toggleClass = function (names, state) {
    var list = String(names === undefined ? '' : names).split(/\s+/);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = 0; j < list.length; j++) {
        if (!list[j]) continue;
        if (state === undefined) this[i].classList.toggle(list[j]);
        else this[i].classList.toggle(list[j], !!state);
      }
    }
    return this;
  };
  JQ.prototype.hasClass = function (name) {
    var node = this[0];
    return isNode(node) ? node.classList.contains(String(name)) : false;
  };
  JQ.prototype.val = function (value) {
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      var tag = tagOf(node);
      if (tag === 'select') {
        if (node.multiple) {
          if (node.selectedValues) return node.selectedValues.slice();
          var selected = [];
          var opts0 = node.options || [];
          for (var i = 0; i < opts0.length; i++) if (optionIsSelected(opts0[i])) selected.push(optionValue(opts0[i]));
          return selected;
        }
        if (node.selectedValues && node.selectedValues.length) return String(node.selectedValues[0]);
        return String(node.value === undefined ? '' : node.value);
      }
      if (tag === 'option') return optionValue(node);
      if (tag === 'input' && (inputTypeOf(node) === 'checkbox' || inputTypeOf(node) === 'radio')) {
        if (node.value !== undefined && node.value !== null && node.value !== '') return String(node.value);
        if (typeof node.getAttribute === 'function') {
          var av = node.getAttribute('value');
          if (av !== null && av !== undefined) return String(av);
        }
        return 'on';
      }
      return node.value;
    }
    for (var j = 0; j < this.length; j++) {
      var target = this[j];
      if (!isNode(target)) continue;
      var next = typeof value === 'function' ? value.call(target, j, jQuery(target).val()) : value;
      var tagN = tagOf(target);
      if (tagN === 'select') {
        var wanted = jQuery.isArray(next) ? next : [next];
        var wantedText = [];
        for (var w = 0; w < wanted.length; w++) wantedText.push(String(wanted[w]));
        if (target.selectedValues !== undefined) {
          target.selectedValues = wantedText;
        } else {
          var options = target.options || [];
          for (var m = 0; m < options.length; m++) {
            options[m].selected = jQuery.inArray(optionValue(options[m]), wantedText) >= 0;
          }
        }
        continue;
      }
      if (tagN === 'input' && (inputTypeOf(target) === 'checkbox' || inputTypeOf(target) === 'radio')) {
        if (jQuery.isArray(next)) {
          var wantedVals = [];
          for (var v = 0; v < next.length; v++) wantedVals.push(String(next[v]));
          target.checked = jQuery.inArray(optionValue(target), wantedVals) >= 0;
        } else {
          target.checked = optionValue(target) === String(next);
        }
        continue;
      }
      target.value = next === null || next === undefined ? '' : next;
    }
    return this;
  };
  JQ.prototype.text = function (value) {
    if (value === undefined) {
      var out = '';
      for (var i = 0; i < this.length; i++) {
        if (isNode(this[i])) out += String(this[i].textContent || '');
      }
      return out;
    }
    for (var j = 0; j < this.length; j++) {
      if (!isNode(this[j])) continue;
      var next = typeof value === 'function' ? value.call(this[j], j, this[j].textContent) : value;
      this[j].textContent = next === null || next === undefined ? '' : String(next);
    }
    return this;
  };
  JQ.prototype.html = function (value) {
    if (value === undefined) {
      var node = this[0];
      return isNode(node) ? String(node.innerHTML || '') : undefined;
    }
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var next = typeof value === 'function' ? value.call(this[i], i, this[i].innerHTML) : value;
      this[i].innerHTML = next === null || next === undefined ? '' : String(next);
      evalScripts(this[i]);
    }
    return this;
  };
  function contentFor(node, content, index, old) {
    if (typeof content === 'function') return content.call(node, index, old);
    return content;
  }
  // Widget stubs (job 00000662): window code calls .draggable()/.droppable()/
  // .resizable() unguarded before showing a window, and checks the live
  // widget back with .data('ui-draggable'). These record the ui-* class and
  // widget data so that flow runs; actual drag physics is not implemented.
  function widgetStub(name) {
    return function (options) {
      if (options === 'destroy') {
        this.removeClass('ui-' + name);
        this.removeData('ui-' + name);
        return this;
      }
      if (typeof options === 'string') return this;
      this.addClass('ui-' + name);
      this.data('ui-' + name, { options: options || {} });
      return this;
    };
  }
  JQ.prototype.draggable = widgetStub('draggable');
  JQ.prototype.droppable = widgetStub('droppable');
  JQ.prototype.resizable = widgetStub('resizable');
  // Real jQuery domManip evaluates <script> nodes in appended markup; the
  // engine's innerHTML parse never does, so do it here (job 00000662) or
  // per-app init scripts inside appointment windows stay dead.
  function evalScripts(node) {
    if (!isNode(node)) return;
    var scripts = [];
    if (node.tagName === 'SCRIPT') scripts.push(node);
    if (node.querySelectorAll) {
      var found = node.querySelectorAll('script');
      for (var i = 0; i < found.length; i++) scripts.push(found[i]);
    }
    for (var j = 0; j < scripts.length; j++) {
      var code = scripts[j].textContent;
      if (!code || !String(code).trim()) continue;
      try { new Function(String(code))(); }
      catch (e) {
        if (typeof __jawn_console === 'function') {
          __jawn_console('error', 'appended script: ' + String(e && e.message || e));
        }
      }
    }
  }
  JQ.prototype.append = function (content) {
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var items = toNodes(contentFor(this[i], content, i, this[i].innerHTML));
      for (var j = 0; j < items.length; j++) {
        var item = (this.length > 1 && isNode(items[j])) ? items[j].cloneNode(true) : items[j];
        if (isNode(item)) { this[i].appendChild(item); evalScripts(item); }
        else this[i].appendChild(g.document.createTextNode(String(item)));
      }
    }
    return this;
  };
  JQ.prototype.prepend = function (content) {
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var items = toNodes(contentFor(this[i], content, i, this[i].innerHTML));
      for (var j = items.length - 1; j >= 0; j--) {
        var item = (this.length > 1 && isNode(items[j])) ? items[j].cloneNode(true) : items[j];
        if (isNode(item)) { this[i].insertBefore(item, this[i].firstChild); evalScripts(item); }
        else this[i].insertBefore(g.document.createTextNode(String(item)), this[i].firstChild);
      }
    }
    return this;
  };
  JQ.prototype.after = function (content) {
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var items = toNodes(contentFor(this[i], content, i, this[i].outerHTML));
      for (var j = items.length - 1; j >= 0; j--) {
        var item = (i > 0 && isNode(items[j])) ? items[j].cloneNode(true) : items[j];
        if (isNode(item)) { this[i].after(item); evalScripts(item); }
        else this[i].after(g.document.createTextNode(String(item)));
      }
    }
    return this;
  };
  JQ.prototype.before = function (content) {
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var items = toNodes(contentFor(this[i], content, i, this[i].outerHTML));
      for (var j = 0; j < items.length; j++) {
        var item = (i > 0 && isNode(items[j])) ? items[j].cloneNode(true) : items[j];
        if (isNode(item)) { this[i].before(item); evalScripts(item); }
        else this[i].before(g.document.createTextNode(String(item)));
      }
    }
    return this;
  };
  JQ.prototype.appendTo = function (target) {
    jQuery(target).append(this);
    return this;
  };
  JQ.prototype.prependTo = function (target) {
    jQuery(target).prepend(this);
    return this;
  };
  JQ.prototype.insertAfter = function (target) {
    jQuery(target).after(this);
    return this;
  };
  JQ.prototype.insertBefore = function (target) {
    jQuery(target).before(this);
    return this;
  };
  JQ.prototype.remove = function (selector) {
    var nodes = selector === undefined ? this.toArray() : this.filter(selector).toArray();
    for (var i = 0; i < nodes.length; i++) {
      var node = nodes[i];
      if (!isNode(node)) continue;
      cleanNodeEvents(node, true);
      cleanNodeData(node, true);
      if (typeof node.remove === 'function') node.remove();
      else if (node.parentNode && typeof node.parentNode.removeChild === 'function') node.parentNode.removeChild(node);
    }
    return this;
  };
  JQ.prototype.detach = function (selector) {
    var nodes = selector === undefined ? this.toArray() : this.filter(selector).toArray();
    for (var i = 0; i < nodes.length; i++) {
      var node = nodes[i];
      if (!isNode(node)) continue;
      if (node.parentNode && typeof node.parentNode.removeChild === 'function') node.parentNode.removeChild(node);
      else if (typeof node.remove === 'function') node.remove();
    }
    return this;
  };
  JQ.prototype.empty = function () {
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node)) continue;
      var kids = node.children ? node.children.slice() : [];
      for (var j = 0; j < kids.length; j++) {
        cleanNodeEvents(kids[j], true);
        cleanNodeData(kids[j], true);
      }
      if (typeof node.replaceChildren === 'function') node.replaceChildren();
      else if (node.childNodes) {
        while (node.childNodes.length) node.removeChild(node.firstChild);
      }
    }
    return this;
  };
  function copyEventsData(src, dst, deep) {
    var srcKey = 'n' + src._id;
    var dstKey = 'n' + dst._id;
    var store = dataStore[srcKey];
    if (store) {
      var copy = Object.create(null);
      var keys = Object.keys(store);
      for (var i = 0; i < keys.length; i++) copy[keys[i]] = store[keys[i]];
      dataStore[dstKey] = copy;
      try { dst[jQuery.expando] = copy; } catch (error) {}
    }
    var events = eventStore[srcKey];
    if (events && events.length) {
      for (var e = 0; e < events.length; e++) {
        var entry = events[e];
        addEvent(dst, entry.rawType, entry.selector, entry.data, entry.fn, false);
      }
    }
    if (deep) {
      var a = src.childNodes || [];
      var b = dst.childNodes || [];
      for (var j = 0; j < a.length && j < b.length; j++) copyEventsData(a[j], b[j], true);
    }
  }
  JQ.prototype.clone = function (withDataAndEvents, deepDataAndEvents) {
    var copyEvents = !!withDataAndEvents;
    var deepCopy = deepDataAndEvents === undefined ? copyEvents : !!deepDataAndEvents;
    var out = [];
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var cloned = this[i].cloneNode(true);
      out.push(cloned);
      if (copyEvents) copyEventsData(this[i], cloned, deepCopy);
    }
    return make(out, this);
  };
  JQ.prototype.replaceWith = function (content) {
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || typeof node.replaceWith !== 'function') continue;
      var items = toNodes(contentFor(node, content, i, node.outerHTML));
      node.replaceWith.apply(node, items);
    }
    return this;
  };
  JQ.prototype.replaceAll = function (target) {
    jQuery(target).replaceWith(this);
    return this;
  };

  var CSS_NUMBER = {
    opacity: 1, zIndex: 1, zoom: 1, lineHeight: 1, fontWeight: 1, flex: 1, flexGrow: 1,
    flexShrink: 1, order: 1, orphans: 1, widows: 1, animationIterationCount: 1,
    columnCount: 1, fillOpacity: 1, strokeMiterlimit: 1
  };
  function camelName(name) {
    return String(name).replace(/-([a-z])/g, function (match) {
      return match.charAt(1).toUpperCase();
    });
  }
  function cssUnitless(name) {
    var text = String(name);
    if (text.indexOf('--') === 0) return true;
    var camel = camelName(text);
    return !!CSS_NUMBER[camel] || !!(jQuery.cssNumber && jQuery.cssNumber[camel]);
  }
  function computedStyleOf(node) {
    if (!isNode(node) || !g.getComputedStyle) return {};
    try { return g.getComputedStyle(node) || {}; } catch (error) { return {}; }
  }
  function computedLength(node, names) {
    if (!isNode(node)) return 0;
    var i;
    if (node.style && typeof node.style.getPropertyValue === 'function') {
      for (i = 0; i < names.length; i++) {
        var inline = node.style.getPropertyValue(cssName(names[i]));
        if (inline) {
          var v = parseFloat(inline);
          if (!isNaN(v)) return v;
        }
      }
    }
    var computed = computedStyleOf(node);
    for (i = 0; i < names.length; i++) {
      var value = computed[names[i]];
      if (value === undefined || value === null || value === '') value = computed[cssName(names[i])];
      if (value !== undefined && value !== null && value !== '') {
        var n = parseFloat(String(value));
        if (!isNaN(n)) return n;
      }
    }
    return 0;
  }
  function boxSides(node, axis, what) {
    if (what === 'padding') {
      return axis === 'width'
        ? computedLength(node, ['paddingLeft', 'padding-left']) + computedLength(node, ['paddingRight', 'padding-right'])
        : computedLength(node, ['paddingTop', 'padding-top']) + computedLength(node, ['paddingBottom', 'padding-bottom']);
    }
    if (what === 'border') {
      return axis === 'width'
        ? computedLength(node, ['borderLeftWidth', 'border-left-width']) + computedLength(node, ['borderRightWidth', 'border-right-width'])
        : computedLength(node, ['borderTopWidth', 'border-top-width']) + computedLength(node, ['borderBottomWidth', 'border-bottom-width']);
    }
    if (what === 'margin') {
      return axis === 'width'
        ? computedLength(node, ['marginLeft', 'margin-left']) + computedLength(node, ['marginRight', 'margin-right'])
        : computedLength(node, ['marginTop', 'margin-top']) + computedLength(node, ['marginBottom', 'margin-bottom']);
    }
    return 0;
  }
  function boxDimension(node, axis) {
    if (!isNode(node)) return 0;
    var padding = boxSides(node, axis, 'padding');
    var border = boxSides(node, axis, 'border');
    var declared = 0;
    var prop = axis === 'width' ? 'width' : 'height';
    if (node.style && typeof node.style.getPropertyValue === 'function') {
      var inline = node.style.getPropertyValue(prop);
      if (inline) { var iv = parseFloat(inline); if (!isNaN(iv)) declared = iv; }
    }
    if (!declared) {
      var computed = computedStyleOf(node);
      if (computed && computed[prop] && computed[prop] !== 'auto') {
        var cv = parseFloat(String(computed[prop]));
        if (!isNaN(cv)) declared = cv;
      }
    }
    if (declared) {
      var computedBox = computedStyleOf(node).boxSizing || '';
      if (!computedBox && node.style && typeof node.style.getPropertyValue === 'function') {
        computedBox = String(node.style.getPropertyValue('box-sizing') || '');
      }
      if (computedBox === 'border-box') declared -= padding + border;
      return declared;
    }
    var rect = node.getBoundingClientRect();
    var total = axis === 'width' ? Number(rect.width) : Number(rect.height);
    if (isNaN(total) || !total) return 0;
    return total - padding - border;
  }
  function isWindowNode(node) {
    return !!node && (node === g || (typeof node === 'object' && node.window === node));
  }
  function scrollNode(node) {
    if (node === g || isWindowNode(node)) {
      var doc = g.document && g.document.documentElement;
      return doc || g.document || null;
    }
    if (isNode(node) && node.nodeType === 9) return node.documentElement || node;
    return node;
  }
  JQ.prototype.css = function (name, value) {
    if (typeof name === 'object' && name !== null) {
      var keys = Object.keys(name);
      for (var k = 0; k < keys.length; k++) this.css(keys[k], name[keys[k]]);
      return this;
    }
    if (jQuery.isArray(name)) {
      var out = {};
      for (var n = 0; n < name.length; n++) out[name[n]] = this.css(name[n]);
      return out;
    }
    var prop = cssName(name);
    var camel = camelName(name);
    var hook = jQuery.cssHooks && (jQuery.cssHooks[String(name)] || jQuery.cssHooks[camel]);
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      if (hook && typeof hook.get === 'function') {
        var hooked = hook.get(node, prop);
        if (hooked !== undefined) return hooked;
      }
      var inline = node.style ? node.style.getPropertyValue(prop) : '';
      if (inline) return inline;
      var computed = computedStyleOf(node);
      if (computed[String(name)] !== undefined) return computed[String(name)];
      if (computed[prop] !== undefined) return computed[prop];
      return computed[camel];
    }
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i]) || !this[i].style) continue;
      var next = typeof value === 'function' ? value.call(this[i], i, jQuery(this[i]).css(name)) : value;
      if (hook && typeof hook.set === 'function') {
        hook.set(this[i], next, prop);
        continue;
      }
      if (next === null || next === undefined || next === '') {
        this[i].style.removeProperty(prop);
      } else {
        var text = next;
        if (typeof next === 'number' && !cssUnitless(name)) text = next + 'px';
        this[i].style.setProperty(prop, String(text));
      }
    }
    return this;
  };
  JQ.prototype.width = function (value) {
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      return boxDimension(node, 'width');
    }
    return this.css('width', typeof value === 'number' ? value + 'px' : value);
  };
  JQ.prototype.height = function (value) {
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      return boxDimension(node, 'height');
    }
    return this.css('height', typeof value === 'number' ? value + 'px' : value);
  };
  JQ.prototype.innerWidth = function () {
    var node = this[0];
    if (!isNode(node)) return undefined;
    return boxDimension(node, 'width') + boxSides(node, 'width', 'padding');
  };
  JQ.prototype.innerHeight = function () {
    var node = this[0];
    if (!isNode(node)) return undefined;
    return boxDimension(node, 'height') + boxSides(node, 'height', 'padding');
  };
  JQ.prototype.outerWidth = function (includeMargin) {
    var node = this[0];
    if (!isNode(node)) return undefined;
    var total = boxDimension(node, 'width') + boxSides(node, 'width', 'padding') + boxSides(node, 'width', 'border');
    if (includeMargin) total += boxSides(node, 'width', 'margin');
    return total;
  };
  JQ.prototype.outerHeight = function (includeMargin) {
    var node = this[0];
    if (!isNode(node)) return undefined;
    var total = boxDimension(node, 'height') + boxSides(node, 'height', 'padding') + boxSides(node, 'height', 'border');
    if (includeMargin) total += boxSides(node, 'height', 'margin');
    return total;
  };
  JQ.prototype.offset = function (value) {
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      var rect = node.getBoundingClientRect();
      return { top: rect.top, left: rect.left };
    }
    for (var i = 0; i < this.length; i++) {
      var target = this[i];
      if (!isNode(target) || !target.style) continue;
      var current = jQuery(target).offset();
      var next = typeof value === 'function' ? value.call(target, i, current) : value;
      if (!next) continue;
      var deltaTop = Number(next.top) - current.top;
      var deltaLeft = Number(next.left) - current.left;
      var position = target.style.getPropertyValue('position');
      if (!position || position === 'static') target.style.setProperty('position', 'relative');
      var baseTop = parseFloat(target.style.getPropertyValue('top')) || 0;
      var baseLeft = parseFloat(target.style.getPropertyValue('left')) || 0;
      if (!isNaN(deltaTop)) target.style.setProperty('top', (baseTop + deltaTop) + 'px');
      if (!isNaN(deltaLeft)) target.style.setProperty('left', (baseLeft + deltaLeft) + 'px');
    }
    return this;
  };
  JQ.prototype.position = function () {
    var node = this[0];
    if (!isNode(node)) return undefined;
    var rect = node.getBoundingClientRect();
    var parent = node.parentElement;
    var base = parent ? parent.getBoundingClientRect() : { top: 0, left: 0 };
    return { top: rect.top - base.top, left: rect.left - base.left };
  };
  JQ.prototype.scrollTop = function (value) {
    if (value === undefined) {
      var node = scrollNode(this[0]);
      return node ? Number(node.scrollTop) || 0 : undefined;
    }
    for (var i = 0; i < this.length; i++) {
      var target = scrollNode(this[i]);
      if (target) target.scrollTop = Number(value);
    }
    return this;
  };
  JQ.prototype.scrollLeft = function (value) {
    if (value === undefined) {
      var node = scrollNode(this[0]);
      return node ? Number(node.scrollLeft) || 0 : undefined;
    }
    for (var i = 0; i < this.length; i++) {
      var target = scrollNode(this[i]);
      if (target) target.scrollLeft = Number(value);
    }
    return this;
  };
  JQ.prototype.show = function () {
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i]) && this[i].style) this[i].style.removeProperty('display');
    }
    return this;
  };
  JQ.prototype.hide = function () {
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i]) && this[i].style) this[i].style.setProperty('display', 'none');
    }
    return this;
  };
  JQ.prototype.toggle = function () {
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i]) || !this[i].style) continue;
      var display = this[i].style.getPropertyValue('display');
      if (display === 'none') this[i].style.removeProperty('display');
      else this[i].style.setProperty('display', 'none');
    }
    return this;
  };

  function eventTypes(types) {
    var text = String(types || '');
    return text.split(/\s+/);
  }
  function parseEventName(raw) {
    var text = String(raw || '');
    var dot = text.indexOf('.');
    if (dot < 0) return { type: text, namespaces: [] };
    var type = text.slice(0, dot);
    var rest = text.slice(dot + 1);
    return { type: type, namespaces: rest ? rest.split('.') : [] };
  }
  function namespaceText(namespaces) {
    return namespaces && namespaces.length ? namespaces.join('.') : '';
  }
  function namespacesMatch(entryNamespaces, wanted) {
    if (!wanted || !wanted.length) return true;
    if (!entryNamespaces || !entryNamespaces.length) return false;
    for (var i = 0; i < wanted.length; i++) {
      var found = false;
      for (var j = 0; j < entryNamespaces.length; j++) {
        if (entryNamespaces[j] === wanted[i]) { found = true; break; }
      }
      if (!found) return false;
    }
    return true;
  }
  function eventGroupFor(node, type) {
    var key = 'n' + node._id + '|' + type;
    var group = eventGroupStore[key];
    if (group) return group;
    group = { node: node, type: type, dirty: true, entries: [], selectorsJson: '[]', listener: null };
    group.listener = function (event) { runEventGroup(group, event); };
    eventGroupStore[key] = group;
    if (typeof node.addEventListener === 'function') {
      node.addEventListener(type, group.listener, false);
    }
    return group;
  }
  function refreshEventGroup(group) {
    var list = eventStore['n' + group.node._id] || [];
    var entries = [];
    var selectors = [];
    for (var i = 0; i < list.length; i++) {
      if (list[i].type !== group.type) continue;
      entries.push(list[i]);
      selectors.push(list[i].selector || '');
    }
    group.entries = entries;
    group.selectorsJson = JSON.stringify(selectors);
    group.dirty = false;
  }
  function runEventGroup(group, event) {
    if (group.dirty) refreshEventGroup(group);
    // Snapshot like the DOM dispatch snapshot each per-entry listener used to
    // get: an entry added during this event waits for the next one; a removed
    // one still runs if it was present when the event started.
    var entries = group.entries.slice();
    if (!entries.length) return;
    var node = group.node;
    var target = event && event.target ? event.target : node;
    var delegated = false;
    for (var d = 0; d < entries.length; d++) {
      if (entries[d].selector) { delegated = true; break; }
    }
    var matchedIds = null;
    if (delegated) {
      var raw = g.__jawn_jquery_delegate_matches(
        node._id, isNode(target) ? target._id : -1, group.selectorsJson);
      try { matchedIds = JSON.parse(String(raw || '[]')); } catch (error) { matchedIds = null; }
    }
    for (var i = 0; i < entries.length; i++) {
      var entryRef = entries[i];
      if (event && event.__jawn_jq_ns && event.__jawn_jq_ns.length
          && !namespacesMatch(entryRef.namespaces, event.__jawn_jq_ns)) continue;
      var matched = node;
      if (entryRef.selector) {
        var matchedId = matchedIds && i < matchedIds.length ? matchedIds[i] : -1;
        if (!(matchedId >= 0)) continue;
        matched = g.__jawn_wrap(matchedId);
        if (!isNode(matched)) continue;
      }
      if (entryRef.once) removeEvent(node, entryRef.rawType, entryRef.selector, entryRef.fn);
      if (event && typeof event === 'object') {
        try { event.delegateTarget = node; } catch (error) {}
        try { if ((event.data === undefined || event.data === null) && entryRef.data !== undefined) event.data = entryRef.data; } catch (error) {}
        try { if (event.namespace === undefined && entryRef.namespace) event.namespace = entryRef.namespace; } catch (error) {}
        if (event.which === undefined && event.keyCode !== undefined) {
          try { event.which = event.keyCode; } catch (error) {}
        }
      }
      var callArgs = [event];
      if (event && event.__jawn_jq_args && event.__jawn_jq_args.length) {
        for (var a = 0; a < event.__jawn_jq_args.length; a++) callArgs.push(event.__jawn_jq_args[a]);
      } else if (entryRef.data !== undefined) {
        callArgs.push(entryRef.data);
      }
      var result = entryRef.fn.apply(matched, callArgs);
      if (result === false && event) {
        if (typeof event.preventDefault === 'function') event.preventDefault();
        if (typeof event.stopPropagation === 'function') event.stopPropagation();
      }
      // stopImmediatePropagation() used to stop the remaining per-entry DOM
      // listeners on this node; the grouped loop must honour it too. Native
      // Events set _immediate; jQuery.Event sets isImmediatePropagationStopped.
      if (event && (event._immediate
          || (typeof event.isImmediatePropagationStopped === 'function'
              && event.isImmediatePropagationStopped()))) break;
    }
  }
  function addEvent(node, rawType, selector, data, fn, once) {
    var parsed = parseEventName(rawType);
    if (!parsed.type) return;
    if (fn === false) fn = function () { return false; };
    if (typeof fn !== 'function') return;
    var key = 'n' + node._id;
    if (!eventStore[key]) eventStore[key] = [];
    var entryRef = {
      type: parsed.type,
      rawType: rawType,
      namespaces: parsed.namespaces,
      namespace: namespaceText(parsed.namespaces),
      selector: selector || null,
      data: data,
      fn: fn,
      once: !!once
    };
    eventStore[key].push(entryRef);
    var group = eventGroupFor(node, parsed.type);
    group.dirty = true;
  }
  function removeEvent(node, rawType, selector, fn) {
    var key = 'n' + node._id;
    var list = eventStore[key];
    if (!list) return;
    var parsed = parseEventName(rawType || '');
    var kept = [];
    var affected = Object.create(null);
    for (var i = 0; i < list.length; i++) {
      var entry = list[i];
      var typeOk = !parsed.type || entry.type === parsed.type;
      var nsOk = parsed.namespaces && parsed.namespaces.length
        ? namespacesMatch(entry.namespaces, parsed.namespaces) : true;
      var selectorOk = !selector || entry.selector === selector;
      var fnOk = !fn || entry.fn === fn;
      if (typeOk && nsOk && selectorOk && fnOk) {
        affected[entry.type] = true;
      } else {
        kept.push(entry);
      }
    }
    eventStore[key] = kept;
    var types = Object.keys(affected);
    for (var t = 0; t < types.length; t++) {
      var type = types[t];
      var group = eventGroupStore[key + '|' + type];
      if (!group) continue;
      var remaining = false;
      for (var k = 0; k < kept.length; k++) {
        if (kept[k].type === type) { remaining = true; break; }
      }
      if (remaining) {
        group.dirty = true;
      } else {
        // No entries left for this node+type: detach the group listener so an
        // input event with no jQuery handlers skips JS dispatch altogether.
        if (typeof node.removeEventListener === 'function') {
          node.removeEventListener(group.type, group.listener, false);
        }
        delete eventGroupStore[key + '|' + type];
      }
    }
  }
  function cleanNodeEvents(node, recurse) {
    if (!isNode(node)) return;
    var key = 'n' + node._id;
    eventStore[key] = [];
    // Drop every group listener for this node (including empty ones left by `off`).
    var prefix = key + '|';
    var groupKeys = Object.keys(eventGroupStore);
    for (var gi = 0; gi < groupKeys.length; gi++) {
      if (groupKeys[gi].indexOf(prefix) !== 0) continue;
      var group = eventGroupStore[groupKeys[gi]];
      if (typeof node.removeEventListener === 'function') {
        node.removeEventListener(group.type, group.listener, false);
      }
      delete eventGroupStore[groupKeys[gi]];
    }
    if (recurse) {
      var kids = node.children || [];
      for (var j = 0; j < kids.length; j++) cleanNodeEvents(kids[j], true);
    }
  }
  // The DOM shim drops its wrapper/listener cache for a removed subtree; clear
  // the jQuery data/event entries keyed by the same node id too so a removed
  // node does not keep its handlers alive (job 00000740).
  globalThis.__jawn_dom_forget_node = function (id) {
    delete eventStore['n' + id];
    delete dataStore['n' + id];
    var prefix = 'n' + id + '|';
    var groupKeys = Object.keys(eventGroupStore);
    for (var gi = 0; gi < groupKeys.length; gi++) {
      if (groupKeys[gi].indexOf(prefix) === 0) delete eventGroupStore[groupKeys[gi]];
    }
  };
  function addEvents(collection, types, selector, data, fn, once) {
    if (types && typeof types === 'object' && !(types instanceof JQ)) {
      var map = types;
      var keys = Object.keys(map);
      if (typeof selector === 'function') { data = undefined; }
      for (var m = 0; m < keys.length; m++) {
        if (typeof map[keys[m]] === 'function') {
          if (typeof selector === 'function') {
            collection.on(keys[m], null, undefined, selector);
          } else {
            collection.on(keys[m], selector || null, data, map[keys[m]]);
          }
        }
      }
      return collection;
    }
    if (typeof selector === 'function') {
      fn = selector;
      selector = null;
      data = undefined;
    } else if (typeof data === 'function') {
      fn = data;
      data = undefined;
    }
    if (typeof fn !== 'function' && fn !== false) return collection;
    var list = eventTypes(types);
    for (var i = 0; i < collection.length; i++) {
      if (!isNode(collection[i])) continue;
      for (var j = 0; j < list.length; j++) {
        if (list[j]) addEvent(collection[i], list[j], selector, data, fn, once);
      }
    }
    return collection;
  }
  JQ.prototype.on = function (types, selector, data, fn) {
    return addEvents(this, types, selector, data, fn, false);
  };
  JQ.prototype.one = function (types, selector, data, fn) {
    return addEvents(this, types, selector, data, fn, true);
  };
  JQ.prototype.off = function (types, selector, fn) {
    if (typeof types === 'function') {
      fn = types;
      types = undefined;
      selector = undefined;
    } else if (typeof selector === 'function') {
      fn = selector;
      selector = undefined;
    }
    var list = types === undefined ? [''] : eventTypes(types);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = 0; j < list.length; j++) {
        removeEvent(this[i], list[j], selector || null, fn || null);
      }
    }
    return this;
  };
  JQ.prototype.bind = function (types, data, fn) {
    return this.on(types, null, data, fn);
  };
  JQ.prototype.unbind = JQ.prototype.off;
  JQ.prototype.delegate = function (selector, types, data, fn) {
    if (typeof data === 'function') { fn = data; data = undefined; }
    return this.on(types, selector, data, fn);
  };
  JQ.prototype.undelegate = function (selector, types, fn) {
    return this.off(types, selector, fn);
  };
  function makeTriggerEvent(base, namespace, args) {
    var event = null;
    if (typeof g.Event === 'function') {
      try { event = new g.Event(base, { bubbles: true, cancelable: true }); }
      catch (error) { event = null; }
    }
    if (!event) event = { type: base, bubbles: true, cancelable: true };
    try {
      event.__jawn_jq_ns = namespace ? namespace.split('.') : [];
      event.__jawn_jq_args = args || [];
      event.namespace = namespace || '';
    } catch (error) {}
    return event;
  }
  function invokeStoredHandlers(node, base, event, args) {
    var key = 'n' + node._id;
    var list = eventStore[key];
    var result;
    if (!list) return result;
    var snapshot = list.slice();
    for (var i = 0; i < snapshot.length; i++) {
      var entry = snapshot[i];
      if (entry.type !== base) continue;
      if (event && event.__jawn_jq_ns && event.__jawn_jq_ns.length
          && !namespacesMatch(entry.namespaces, event.__jawn_jq_ns)) continue;
      var allArgs = [event];
      for (var a = 0; a < (args || []).length; a++) allArgs.push(args[a]);
      if (entry.selector) {
        var target = event && event.target ? event.target : node;
        var matched = null;
        if (isNode(target) && typeof target.closest === 'function') {
          try { matched = target.closest(entry.selector); } catch (error) { matched = null; }
        }
        if (!matched || !g.__jawn_jquery_contains(node._id, matched._id)) continue;
        try { event.currentTarget = matched; } catch (error) {}
        result = entry.fn.apply(matched, allArgs);
      } else {
        result = entry.fn.apply(node, allArgs);
      }
    }
    return result;
  }
  JQ.prototype.trigger = function (type, data) {
    var base;
    var namespace;
    var userEvent = null;
    if (type && typeof type === 'object' && type.type) {
      userEvent = type;
      base = String(userEvent.type);
      namespace = userEvent.namespace || '';
    } else {
      var parsed = parseEventName(String(type || ''));
      base = parsed.type;
      namespace = namespaceText(parsed.namespaces);
    }
    var args = data === undefined ? [] : (jQuery.isArray(data) ? data : [data]);
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node)) continue;
      var current = userEvent || makeTriggerEvent(base, namespace, args);
      if (userEvent) {
        try { if (namespace) current.__jawn_jq_ns = namespace.split('.'); } catch (error) {}
        try { if (args.length) current.__jawn_jq_args = args; } catch (error) {}
      }
      try { if (current.target === undefined) current.target = node; current.delegateTarget = node; } catch (error) {}
      if (typeof node.dispatchEvent === 'function') {
        try { node.dispatchEvent(current); continue; } catch (error) {}
      }
      invokeStoredHandlers(node, base, current, args);
    }
    return this;
  };
  JQ.prototype.triggerHandler = function (type, data) {
    var node = this[0];
    if (!isNode(node)) return undefined;
    var parsed = parseEventName(String(type || ''));
    var namespace = namespaceText(parsed.namespaces);
    var args = data === undefined ? [] : (jQuery.isArray(data) ? data : [data]);
    var event = makeTriggerEvent(parsed.type, namespace, args);
    try { event.target = node; event.delegateTarget = node; } catch (error) {}
    return invokeStoredHandlers(node, parsed.type, event, args);
  };

  var eventNames = ['click', 'dblclick', 'change', 'input', 'submit', 'keydown', 'keyup',
    'keypress', 'focus', 'blur', 'mousedown', 'mouseup', 'mousemove', 'mouseover',
    'mouseout', 'mouseenter', 'mouseleave', 'scroll', 'resize'];
  (function () {
    for (var i = 0; i < eventNames.length; i++) {
      (function (name) {
        JQ.prototype[name] = function (handler, data) {
          if (typeof handler === 'function') return this.on(name, null, data, handler);
          if (handler === false) return this.on(name, null, data, false);
          return this.trigger(name, handler);
        };
      })(eventNames[i]);
    }
  })();
  // jQuery's global ajax event shortcuts (jQuery 3 sets each to this.on).
  // The real Manager bundle registers $(document).ajaxSuccess(...) at load
  // (job 00001165: without these the bundle failed with "ajaxSuccess is not
  // a function" on the native core).
  var ajaxEventShortcuts = ['ajaxStart', 'ajaxStop', 'ajaxComplete', 'ajaxError', 'ajaxSuccess', 'ajaxSend'];
  for (var aj = 0; aj < ajaxEventShortcuts.length; aj++) {
    (function (type) {
      JQ.prototype[type] = function (fn) { return this.on(type, fn); };
    })(ajaxEventShortcuts[aj]);
  }
  JQ.prototype.hover = function (over, out) {
    this.on('mouseenter', over);
    if (typeof out === 'function') this.on('mouseleave', out);
    return this;
  };

  JQ.prototype.data = function (key, value) {
    if (key === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      var merged = {};
      var attrs = dataAttrsOf(node);
      var attrNames = Object.keys(attrs);
      for (var a = 0; a < attrNames.length; a++) {
        var attrName = String(attrNames[a]);
        if (attrName.indexOf('data-') !== 0) continue;
        merged[jQuery.camelCase(attrName.slice(5))] = parseDataValue(attrs[attrNames[a]]);
      }
      var store = dataFor(node);
      var keys = Object.keys(store);
      for (var k = 0; k < keys.length; k++) merged[keys[k]] = store[keys[k]];
      return merged;
    }
    if (typeof key === 'object' && key !== null) {
      var names = Object.keys(key);
      for (var m = 0; m < names.length; m++) this.data(names[m], key[names[m]]);
      return this;
    }
    if (value === undefined) {
      var target = this[0];
      if (!isNode(target)) return undefined;
      var entry = dataFor(target);
      if (entry[key] !== undefined) return entry[key];
      var attrs = dataAttrsOf(target);
      var attrKey = dataAttrName(key);
      if (attrs && attrs[attrKey] !== undefined) {
        var parsed = parseDataValue(attrs[attrKey]);
        entry[key] = parsed;
        return parsed;
      }
      var attr = typeof target.getAttribute === 'function' ? target.getAttribute(attrKey) : null;
      if (attr !== null && attr !== undefined) {
        var parsed2 = parseDataValue(attr);
        entry[key] = parsed2;
        return parsed2;
      }
      return undefined;
    }
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var next = typeof value === 'function' ? value.call(this[i], i, jQuery(this[i]).data(key)) : value;
      dataFor(this[i])[key] = next;
    }
    return this;
  };
  function dataAttrsOf(node) {
    if (typeof g.__jawn_jquery_data_attrs !== 'function') return {};
    try { return JSON.parse(String(g.__jawn_jquery_data_attrs(node._id))) || {}; } catch (error) { return {}; }
  }
  JQ.prototype.removeData = function (key) {
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node)) continue;
      if (key === undefined) {
        dataStore['n' + node._id] = Object.create(null);
        try { node[jQuery.expando] = undefined; } catch (error) {}
        continue;
      }
      var store = dataFor(node);
      var names = String(key).split(/\s+/);
      for (var j = 0; j < names.length; j++) {
        var name = names[j];
        if (!name) continue;
        store[name] = undefined;
      }
    }
    return this;
  };

  // ----- Deferred and Ajax (A4.8.3) ----------------------------------
  var HEX = '0123456789ABCDEF';
  function hex2(code) {
    return HEX.charAt((code >> 4) & 15) + HEX.charAt(code & 15);
  }
  function encodeParam(value) {
    var text = String(value === null || value === undefined ? '' : value);
    var safe = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*\'()';
    var out = '';
    for (var i = 0; i < text.length; i++) {
      var code = text.charCodeAt(i);
      if (code >= 55296 && code <= 56319 && i + 1 < text.length) {
        var low = text.charCodeAt(i + 1);
        if (low >= 56320 && low <= 57343) {
          code = 65536 + ((code - 55296) << 10) + (low - 56320);
          i++;
        }
      }
      if (code < 128) {
        var ch = text.charAt(i);
        if (safe.indexOf(ch) >= 0) out += ch;
        else out += '%' + hex2(code);
      } else if (code < 2048) {
        out += '%' + hex2(192 | (code >> 6)) + '%' + hex2(128 | (code & 63));
      } else if (code < 65536) {
        out += '%' + hex2(224 | (code >> 12))
          + '%' + hex2(128 | ((code >> 6) & 63))
          + '%' + hex2(128 | (code & 63));
      } else {
        out += '%' + hex2(240 | (code >> 18))
          + '%' + hex2(128 | ((code >> 12) & 63))
          + '%' + hex2(128 | ((code >> 6) & 63))
          + '%' + hex2(128 | (code & 63));
      }
    }
    return out;
  }
  function paramValue(value) { return encodeParam(value); }
  function serializeValue(prefix, value, traditional, out) {
    if (value === null || value === undefined || typeof value === 'function') return;
    if (typeof value === 'object' && typeof value.getTime === 'function') {
      value = typeof value.toISOString === 'function' ? value.toISOString() : String(value);
    }
    if (jQuery.isArray(value)) {
      for (var i = 0; i < value.length; i++) {
        if (traditional) serializeValue(prefix, value[i], traditional, out);
        else serializeValue(prefix + '[]', value[i], traditional, out);
      }
      return;
    }
    if (typeof value === 'object' && !traditional) {
      var keys = Object.keys(value);
      for (var j = 0; j < keys.length; j++) {
        var key = keys[j];
        var next = prefix ? prefix + '[' + key + ']' : key;
        serializeValue(next, value[key], traditional, out);
      }
      return;
    }
    if (typeof value === 'object') {
      out.push(encodeParam(prefix) + '=' + paramValue(String(value)));
      return;
    }
    out.push(encodeParam(prefix) + '=' + paramValue(value));
  }
  function serializeData(data, traditional) {
    if (typeof data === 'string') return data;
    if (!data || typeof data !== 'object') return '';
    var parts = [];
    var keys = Object.keys(data);
    for (var i = 0; i < keys.length; i++) {
      serializeValue(keys[i], data[keys[i]], !!traditional, parts);
    }
    return parts.join('&');
  }
  jQuery.param = function (data, traditional) { return serializeData(data, traditional); };
  function serializeFields(form) {
    var elements = (form && form.elements) || [];
    var fields = [];
    for (var i = 0; i < elements.length; i++) {
      var el = elements[i];
      if (!el || !el.name || el.disabled) continue;
      var type = String(el.type || '').toLowerCase();
      if (type === 'file' || type === 'submit' || type === 'button' || type === 'reset' || type === 'image') continue;
      var tag = String(el.nodeName || '').toLowerCase();
      if (tag === 'select') {
        var options = el.options || [];
        for (var j = 0; j < options.length; j++) {
          if (options[j].selected && !options[j].disabled) fields.push({ name: el.name, value: String(options[j].value) });
        }
        continue;
      }
      if ((type === 'checkbox' || type === 'radio') && !el.checked) continue;
      fields.push({ name: el.name, value: String(el.value === undefined || el.value === null ? '' : el.value) });
    }
    return fields;
  }
  JQ.prototype.serializeArray = function () {
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var element = this[i];
      if (!element) continue;
      var form = String(element.nodeName || '').toLowerCase() === 'form' ? element : (element.elements ? element : null);
      if (!form) continue;
      var fields = serializeFields(form);
      for (var j = 0; j < fields.length; j++) out.push(fields[j]);
    }
    return out;
  };
  JQ.prototype.serialize = function () {
    var fields = this.serializeArray();
    var parts = [];
    for (var i = 0; i < fields.length; i++) {
      parts.push(encodeParam(fields[i].name) + '=' + encodeParam(fields[i].value));
    }
    return parts.join('&');
  };

  function argsOf(a, b, c, d) {
    var out = [];
    if (a !== undefined) out.push(a);
    if (b !== undefined) out.push(b);
    if (c !== undefined) out.push(c);
    if (d !== undefined) out.push(d);
    return out;
  }

  function createDeferred() {
    var state = 'pending';
    var context = null;
    var values = [];
    var doneList = [];
    var failList = [];
    var progressList = [];
    var api = {};

    function invoke(list, ctx, args) {
      for (var i = 0; i < list.length; i++) list[i].apply(ctx, args);
    }
    function settle(nextState, ctx, args) {
      if (state !== 'pending') return;
      state = nextState;
      context = ctx;
      values = args || [];
      var list = nextState === 'resolved' ? doneList : failList;
      doneList = [];
      failList = [];
      progressList = [];
      invoke(list, context, values);
    }
    function resolveWith(ctx, args) {
      settle('resolved', ctx, args || []);
      return api;
    }
    function rejectWith(ctx, args) {
      settle('rejected', ctx, args || []);
      return api;
    }
    function notifyWith(ctx, args) {
      if (state !== 'pending') return api;
      invoke(progressList.slice(), ctx, args || []);
      return api;
    }
    function makeHandler(next, kind, handler) {
      return function (a, b, c, d) {
        var ctx = this;
        var incoming = argsOf(a, b, c, d);
        if (typeof handler !== 'function') {
          if (kind === 'done') next.resolveWith(ctx, incoming);
          else next.rejectWith(ctx, incoming);
          return;
        }
        var result;
        try {
          result = handler.apply(ctx, incoming);
        } catch (error) {
          next.rejectWith(ctx, [error]);
          return;
        }
        if (result && typeof result.then === 'function') {
          result.then(
            function (a1, b1, c1, d1) { next.resolveWith(this, argsOf(a1, b1, c1, d1)); },
            function (a1, b1, c1, d1) { next.rejectWith(this, argsOf(a1, b1, c1, d1)); }
          );
        } else {
          next.resolveWith(ctx, argsOf(result));
        }
      };
    }
    function then(onDone, onFail, onProgress) {
      var next = createDeferred();
      var doneH = makeHandler(next, 'done', onDone);
      var failH = makeHandler(next, 'fail', onFail);
      if (state === 'resolved') {
        doneH.apply(context, values);
      } else if (state === 'rejected') {
        failH.apply(context, values);
      } else {
        doneList.push(doneH);
        failList.push(failH);
        progressList.push(function (a, b, c, d) {
          var incoming = argsOf(a, b, c, d);
          if (typeof onProgress === 'function') {
            try { next.notifyWith(this, argsOf(onProgress.apply(this, incoming))); }
            catch (error) { next.rejectWith(this, [error]); }
          } else {
            next.notifyWith(this, incoming);
          }
        });
      }
      return next;
    }
    function done(fn) {
      if (typeof fn === 'function') {
        if (state === 'resolved') fn.apply(context, values);
        else if (state === 'pending') doneList.push(fn);
      }
      return api;
    }
    function fail(fn) {
      if (typeof fn === 'function') {
        if (state === 'rejected') fn.apply(context, values);
        else if (state === 'pending') failList.push(fn);
      }
      return api;
    }
    function always(fn) {
      done(fn);
      fail(fn);
      return api;
    }
    function progress(fn) {
      if (typeof fn === 'function' && state === 'pending') progressList.push(fn);
      return api;
    }
    api.resolve = function (a, b, c, d) { return resolveWith(api, argsOf(a, b, c, d)); };
    api.reject = function (a, b, c, d) { return rejectWith(api, argsOf(a, b, c, d)); };
    api.notify = function (a, b, c, d) { return notifyWith(api, argsOf(a, b, c, d)); };
    api.resolveWith = resolveWith;
    api.rejectWith = rejectWith;
    api.notifyWith = notifyWith;
    api.then = then;
    api.pipe = then;
    api.done = done;
    api.fail = fail;
    api.always = always;
    api.progress = progress;
    api.state = function () { return state; };
    api.promise = function (target) {
      if (target && typeof target === 'object') {
        var names = ['resolve', 'reject', 'notify', 'resolveWith', 'rejectWith',
          'notifyWith', 'then', 'pipe', 'done', 'fail', 'always', 'progress',
          'state', 'promise', 'catch'];
        for (var i = 0; i < names.length; i++) target[names[i]] = api[names[i]];
        return target;
      }
      return api;
    };
    api.catch = function (onFail) { return then(null, onFail); };
    return api;
  }

  jQuery.Deferred = function (fn) {
    var deferred = createDeferred();
    if (typeof fn === 'function') fn.call(deferred, deferred);
    return deferred;
  };
  jQuery.when = function (a, b, c, d) {
    var items = argsOf(a, b, c, d);
    if (items.length === 0) return jQuery.Deferred().resolve().promise();
    if (items.length === 1) {
      var only = items[0];
      if (only && typeof only.then === 'function') return only.then();
      var single = jQuery.Deferred();
      single.resolve(only);
      return single.promise();
    }
    var master = jQuery.Deferred();
    var remaining = items.length;
    var results = [];
    for (var i = 0; i < items.length; i++) results.push(undefined);
    function check() {
      if (remaining === 0) master.resolveWith(master, results);
    }
    (function () {
      for (var j = 0; j < items.length; j++) {
        (function (index, item) {
          if (item && typeof item.then === 'function') {
            item.then(
              function (v) { results[index] = v; remaining--; check(); },
              function (e) { master.rejectWith(master, argsOf(e)); }
            );
          } else {
            results[index] = item;
            remaining--;
          }
        })(j, items[j]);
      }
    })();
    check();
    return master.promise();
  };

  var ajaxSettings = {};
  var ajaxPrefilters = [];
  jQuery.active = 0;
  function mergeOptions(base, extra) {
    var out = {};
    var keys = Object.keys(base || {});
    for (var i = 0; i < keys.length; i++) out[keys[i]] = base[keys[i]];
    if (extra && typeof extra === 'object') {
      keys = Object.keys(extra);
      for (var j = 0; j < keys.length; j++) out[keys[j]] = extra[keys[j]];
    }
    return out;
  }
  jQuery.ajaxSetup = function (options) {
    if (options && typeof options === 'object') jQuery.extend(ajaxSettings, options);
    return ajaxSettings;
  };
  jQuery.ajaxPrefilter = function (dataTypes, handler) {
    if (typeof dataTypes === 'function') {
      ajaxPrefilters.push({ types: null, fn: dataTypes });
    } else if (typeof handler === 'function') {
      ajaxPrefilters.push({ types: String(dataTypes || ''), fn: handler });
    }
  };
  function parseAjaxData(text, dataType, xhr) {
    var kind = String(dataType || '').toLowerCase();
    var contentType = '';
    try { contentType = String(xhr.getResponseHeader('Content-Type') || ''); }
    catch (error) { contentType = ''; }
    if (!kind) {
      if (contentType.indexOf('json') >= 0) kind = 'json';
      else if (contentType.indexOf('html') >= 0) kind = 'html';
      else kind = 'text';
    }
    if (kind === 'json') {
      if (!text) return null;
      return JSON.parse(text);
    }
    return text;
  }
  jQuery.ajax = function (urlOrOptions, maybeOptions) {
    var options;
    if (typeof urlOrOptions === 'string') {
      options = (maybeOptions && typeof maybeOptions === 'object')
        ? mergeOptions(maybeOptions, { url: urlOrOptions })
        : { url: urlOrOptions };
    } else {
      options = urlOrOptions && typeof urlOrOptions === 'object' ? urlOrOptions : {};
    }
    var settings = mergeOptions(ajaxSettings, options);
    var method = String(settings.type || settings.method || 'GET').toUpperCase();
    var async = settings.async !== false;
    var dataType = settings.dataType ? String(settings.dataType) : '';
    var body = null;
    var query = '';
    if (settings.data !== undefined && settings.data !== null) {
      var traditional = settings.traditional === undefined ? ajaxSettings.traditional : settings.traditional;
      var serialized = settings.processData === false
        ? (typeof settings.data === 'string' ? settings.data : serializeData(settings.data, traditional))
        : serializeData(settings.data, traditional);
      if (method === 'GET' || method === 'HEAD') query = serialized;
      else body = serialized;
    }
    var url = String(settings.url || '');
    if (query) url += (url.indexOf('?') >= 0 ? '&' : '?') + query;
    if (settings.cache === false && (method === 'GET' || method === 'HEAD')) {
      url += (url.indexOf('?') >= 0 ? '&' : '?') + '_=' + jQuery.now();
    }

    var jqXHR = createDeferred();
    var xhr = null;
    var completed = false;
    var globalStarted = false;
    var headers = settings.headers && typeof settings.headers === 'object' ? settings.headers : {};
    jqXHR.status = 0;
    jqXHR.statusText = '';
    jqXHR.readyState = 0;
    jqXHR.responseText = '';
    jqXHR.responseJSON = undefined;
    jqXHR.setRequestHeader = function (name, value) {
      headers[String(name)] = String(value);
      return jqXHR;
    };
    jqXHR.getResponseHeader = function (name) {
      if (xhr && typeof xhr.getResponseHeader === 'function') return xhr.getResponseHeader(String(name));
      return null;
    };
    jqXHR.getAllResponseHeaders = function () {
      if (xhr && typeof xhr.getAllResponseHeaders === 'function') return xhr.getAllResponseHeaders();
      return '';
    };
    function finish(ok, status, statusText, textStatus, data) {
      if (completed) return;
      completed = true;
      jqXHR.status = status;
      jqXHR.statusText = statusText || '';
      jqXHR.readyState = 4;
      jqXHR.responseText = xhr ? String(xhr.responseText || '') : '';
      var context = settings.context || settings;
      if (ok) {
        if (data && typeof data === 'object') jqXHR.responseJSON = data;
        jqXHR.resolveWith(context, [data, textStatus || 'success', jqXHR]);
        if (typeof settings.success === 'function') settings.success.call(context, data, textStatus || 'success', jqXHR);
      } else {
        jqXHR.rejectWith(context, [jqXHR, textStatus || 'error', statusText || '']);
        if (typeof settings.error === 'function') settings.error.call(context, jqXHR, textStatus || 'error', statusText || '');
      }
      if (settings.statusCode && typeof settings.statusCode === 'object') {
        var callback = settings.statusCode[String(status)];
        if (typeof callback === 'function') callback.call(context, jqXHR, textStatus || '', statusText || '');
      }
      if (globalStarted) {
        try {
          jQuery(document).trigger(ok ? 'ajaxSuccess' : 'ajaxError',
            [jqXHR, settings, textStatus || (ok ? 'success' : 'error')]);
        } catch (error) {}
      }
      if (typeof settings.complete === 'function') {
        settings.complete.call(context, jqXHR, textStatus || (ok ? 'success' : 'error'));
      }
      if (globalStarted) {
        globalStarted = false;
        try {
          jQuery(document).trigger('ajaxComplete', [jqXHR, settings]);
          jQuery.active = (jQuery.active || 1) - 1;
          if (!jQuery.active) {
            jQuery.active = 0;
            jQuery(document).trigger('ajaxStop');
          }
        } catch (error) {}
      }
    }
    jqXHR.abort = function (statusText) {
      if (xhr && typeof xhr.abort === 'function') xhr.abort();
      if (!completed) finish(false, 0, statusText || 'abort', statusText || 'abort', null);
      return jqXHR;
    };

    var original = mergeOptions({}, settings);
    for (var p = 0; p < ajaxPrefilters.length; p++) {
      var prefilter = ajaxPrefilters[p];
      if (prefilter.types && prefilter.types !== '*' && dataType
          && prefilter.types.indexOf(dataType) < 0) continue;
      var changed = prefilter.fn.call(settings, settings, original, jqXHR);
      if (changed === false) {
        finish(false, 0, '', 'abort', null);
        return jqXHR;
      }
      if (typeof changed === 'string') {
        dataType = changed;
        settings.dataType = changed;
      }
    }
    if (typeof settings.beforeSend === 'function') {
      if (settings.beforeSend.call(settings.context || settings, jqXHR, settings) === false) {
        finish(false, 0, '', 'abort', null);
        return jqXHR;
      }
    }
    var XHR = g.XMLHttpRequest;
    if (typeof XHR !== 'function') {
      finish(false, 0, '', 'error', null);
      return jqXHR;
    }
    try {
      xhr = new XHR();
      jqXHR.readyState = 1;
      xhr.open(method, url, async);
      xhr.timeout = Number(settings.timeout) || 0;
      xhr.withCredentials = !!settings.withCredentials
        || !!(settings.xhrFields && settings.xhrFields.withCredentials);
      xhr.setRequestHeader('X-Requested-With', 'XMLHttpRequest');
      if (body !== null && settings.contentType !== false) {
        xhr.setRequestHeader('Content-Type', settings.contentType !== undefined
          ? String(settings.contentType) : 'application/x-www-form-urlencoded; charset=UTF-8');
      }
      var headerNames = Object.keys(headers);
      for (var h = 0; h < headerNames.length; h++) {
        xhr.setRequestHeader(headerNames[h], headers[headerNames[h]]);
      }
    } catch (error) {
      finish(false, 0, error && error.message ? String(error.message) : String(error), 'error', null);
      return jqXHR;
    }
    xhr.onload = function () {
      var status = Number(xhr.status) || 0;
      var ok = (status >= 200 && status < 300) || status === 304;
      if (!ok) {
        finish(false, status, xhr.statusText || '', 'error', null);
        return;
      }
      var text = String(xhr.responseText || '');
      var data;
      try { data = parseAjaxData(text, dataType, xhr); }
      catch (error) {
        finish(false, status, xhr.statusText || '', 'parsererror', null);
        return;
      }
      if (typeof settings.dataFilter === 'function') {
        try { data = settings.dataFilter.call(settings.context || settings, data, dataType); }
        catch (error) {
          finish(false, status, xhr.statusText || '', 'parsererror', null);
          return;
        }
      }
      finish(true, status, xhr.statusText || '', 'success', data);
    };
    xhr.onerror = function () {
      finish(false, Number(xhr.status) || 0, xhr.statusText || '', 'error', null);
    };
    xhr.ontimeout = function () {
      finish(false, 0, xhr.statusText || '', 'timeout', null);
    };
    xhr.onabort = function () {
      finish(false, 0, xhr.statusText || '', 'abort', null);
    };
    if (settings.global !== false) {
      try {
        if (!jQuery.active) jQuery(document).trigger('ajaxStart');
        jQuery.active = (jQuery.active || 0) + 1;
        globalStarted = true;
        jQuery(document).trigger('ajaxSend', [jqXHR, settings]);
      } catch (error) {}
    }
    try {
      xhr.send(body === null ? null : body);
    } catch (error) {
      finish(false, 0, error && error.message ? String(error.message) : String(error), 'error', null);
    }
    return jqXHR;
  };

  function ajaxHelper(type, url, data, success, dataType) {
    if (typeof data === 'function') {
      dataType = success;
      success = data;
      data = undefined;
    }
    var options = { url: url, type: type };
    if (data !== undefined) options.data = data;
    if (typeof success === 'function') options.success = success;
    if (dataType) options.dataType = dataType;
    return jQuery.ajax(options);
  }
  jQuery.get = function (url, data, success, dataType) {
    return ajaxHelper('GET', url, data, success, dataType);
  };
  jQuery.post = function (url, data, success, dataType) {
    return ajaxHelper('POST', url, data, success, dataType);
  };
  jQuery.getJSON = function (url, data, success) {
    if (typeof data === 'function') {
      success = data;
      data = undefined;
    }
    return ajaxHelper('GET', url, data, success, 'json');
  };
  jQuery.getScript = function (url, success) {
    return ajaxHelper('GET', url, undefined, success, 'script');
  };

  // ----- effects, queues, wrapping and Ajax load (A4.8.3b) ------------
  var animations = Object.create(null);
  var fxQueues = Object.create(null);
  var fxRunning = Object.create(null);
  var fxWaiters = Object.create(null);
  function addFxWaiter(key, fn) {
    if (!fxWaiters[key]) fxWaiters[key] = [];
    fxWaiters[key].push(fn);
  }
  function notifyFxIdle(key) {
    var list = fxWaiters[key];
    if (!list || !list.length) return;
    delete fxWaiters[key];
    for (var i = 0; i < list.length; i++) {
      try { list[i](); } catch (error) {}
    }
  }

  function initialStyle(node, prop, name) {
    var raw = node.style ? node.style.getPropertyValue(prop) : '';
    if (!raw) {
      var computed = g.getComputedStyle ? g.getComputedStyle(node) : {};
      raw = computed[name] !== undefined ? computed[name] : computed[prop];
    }
    if (raw === undefined || raw === null || raw === '') {
      if (prop === 'opacity') raw = '1';
      else if (prop === 'width' || prop === 'height') {
        var rect = node.getBoundingClientRect();
        raw = (prop === 'width' ? rect.width : rect.height) + 'px';
      } else {
        raw = '0px';
      }
    }
    return String(raw);
  }
  function splitUnit(raw) {
    var text = String(raw);
    var num = parseFloat(text);
    if (isNaN(num)) num = 0;
    var unit = text.replace(/^[-+0-9.eE]+/, '');
    return { num: num, unit: unit };
  }
  function applySpecs(node, specs, fraction) {
    for (var i = 0; i < specs.length; i++) {
      var spec = specs[i];
      var value = spec.from + (spec.to - spec.from) * fraction;
      if (node.style) node.style.setProperty(spec.prop, String(value) + spec.unit);
    }
  }
  function normalizeDuration(duration, complete) {
    var speeds = (jQuery.fx && jQuery.fx.speeds) || {};
    var fallback = speeds._default !== undefined ? Number(speeds._default) : 400;
    if (typeof duration === 'function') return { ms: fallback, complete: duration };
    if (duration === undefined || duration === null) duration = fallback;
    if (typeof duration === 'string') {
      if (speeds[duration] !== undefined) duration = speeds[duration];
      else if (duration === 'fast') duration = 200;
      else if (duration === 'slow') duration = 600;
    }
    var ms = Number(duration);
    if (isNaN(ms) || ms < 0) ms = fallback;
    if (jQuery.fx && jQuery.fx.off) ms = 0;
    return { ms: ms, complete: complete };
  }
  function easingFunction(easing) {
    if (typeof easing === 'function') return easing;
    if (typeof easing === 'string' && jQuery.easing
        && Object.prototype.hasOwnProperty.call(jQuery.easing, easing)
        && typeof jQuery.easing[easing] === 'function') {
      return jQuery.easing[easing];
    }
    return null;
  }
  function runAnimation(node, properties, duration, complete, easing) {
    var timing = normalizeDuration(duration, complete);
    var ease = easingFunction(easing);
    var names = Object.keys(properties);
    var specs = [];
    for (var i = 0; i < names.length; i++) {
      var name = names[i];
      var prop = cssName(name);
      var targetRaw = properties[name];
      var currentRaw = initialStyle(node, prop, name);
      var current = splitUnit(currentRaw);
      var target;
      if (typeof targetRaw === 'number') {
        target = { num: targetRaw, unit: prop === 'opacity' ? '' : (current.unit || 'px') };
      } else {
        target = splitUnit(targetRaw);
        if (!target.unit && prop !== 'opacity') target.unit = current.unit || 'px';
      }
      specs.push({
        prop: prop,
        from: parseFloat(currentRaw) || 0,
        to: target.num,
        unit: prop === 'opacity' ? '' : target.unit
      });
    }
    if (timing.ms <= 0 || typeof setTimeout !== 'function') {
      applySpecs(node, specs, 1);
      if (typeof timing.complete === 'function') timing.complete.call(node);
      return null;
    }
    var active = 0;
    var activeKeys = Object.keys(animations);
    for (var a = 0; a < activeKeys.length; a++) {
      if (animations[activeKeys[a]] && !animations[activeKeys[a]].done) active++;
    }
    if (active >= Number(CAPS.max_animations)) {
      applySpecs(node, specs, 1);
      if (typeof timing.complete === 'function') timing.complete.call(node);
      return null;
    }
    var key = 'n' + node._id;
    var state = { timer: null, specs: specs, complete: timing.complete, done: false };
    animations[key] = state;
    var elapsed = 0;
    function finish() {
      if (state.done) return;
      state.done = true;
      if (state.timer !== null && typeof clearTimeout === 'function') clearTimeout(state.timer);
      applySpecs(node, specs, 1);
      animations[key] = null;
      notifyFxIdle(key);
      if (typeof timing.complete === 'function') timing.complete.call(node);
    }
    state.finish = finish;
    function step() {
      if (state.done) return;
      elapsed += 16;
      var fraction = elapsed / timing.ms;
      if (fraction >= 1) {
        finish();
        return;
      }
      var eased = ease ? ease(fraction) : fraction;
      if (typeof eased !== 'number' || !(eased >= -1e9 && eased <= 1e9)) eased = fraction;
      applySpecs(node, specs, eased);
      state.timer = setTimeout(step, 16);
    }
    state.timer = setTimeout(step, 16);
    return state;
  }

  JQ.prototype.animate = function (properties, duration, easing, complete) {
    if (duration && typeof duration === 'object') {
      var options = duration;
      if (typeof options.complete === 'function') complete = options.complete;
      if (options.easing !== undefined) easing = options.easing;
      duration = options.duration;
    }
    if (typeof easing === 'function' && complete === undefined) {
      complete = easing;
      easing = undefined;
    }
    if (typeof duration === 'function') {
      complete = duration;
      duration = undefined;
    }
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i]) && this[i].style) {
        runAnimation(this[i], properties, duration, complete, easing);
      }
    }
    return this;
  };
  JQ.prototype.stop = function (clearQueue, jumpToEnd) {
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node)) continue;
      var key = 'n' + node._id;
      var state = animations[key];
      if (state && !state.done) {
        if (state.timer !== null && typeof clearTimeout === 'function') clearTimeout(state.timer);
        state.done = true;
        if (jumpToEnd) applySpecs(node, state.specs, 1);
        animations[key] = null;
        notifyFxIdle(key);
        if (typeof state.complete === 'function') state.complete.call(node);
      }
      if (clearQueue) fxQueues['n' + node._id + ':fx'] = [];
    }
    return this;
  };
  JQ.prototype.finish = function () {
    return this.stop(true, true);
  };
  JQ.prototype.fadeIn = function (duration, complete) {
    for (var i = 0; i < this.length; i++) {
      (function (node) {
        if (!isNode(node) || !node.style) return;
        if (node.style.getPropertyValue('display') === 'none') node.style.removeProperty('display');
        node.style.setProperty('opacity', '0');
        runAnimation(node, { opacity: 1 }, duration, complete);
      })(this[i]);
    }
    return this;
  };
  JQ.prototype.fadeOut = function (duration, complete) {
    for (var i = 0; i < this.length; i++) {
      (function (node) {
        if (!isNode(node) || !node.style) return;
        runAnimation(node, { opacity: 0 }, duration, function () {
          node.style.setProperty('display', 'none');
          if (typeof complete === 'function') complete.call(node);
        });
      })(this[i]);
    }
    return this;
  };
  JQ.prototype.fadeToggle = function (duration, complete) {
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.style) continue;
      var hidden = node.style.getPropertyValue('display') === 'none'
        || node.style.getPropertyValue('opacity') === '0';
      this.eq(i)[hidden ? 'fadeIn' : 'fadeOut'](duration, complete);
    }
    return this;
  };
  JQ.prototype.fadeTo = function (duration, opacity, complete) {
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i]) && this[i].style) {
        runAnimation(this[i], { opacity: Number(opacity) }, duration, complete);
      }
    }
    return this;
  };
  JQ.prototype.slideDown = function (duration, complete) {
    for (var i = 0; i < this.length; i++) {
      (function (node) {
        if (!isNode(node) || !node.style) return;
        if (node.style.getPropertyValue('display') === 'none') node.style.removeProperty('display');
        var rect = node.getBoundingClientRect();
        var height = rect.height;
        if (!height) {
          node.style.removeProperty('height');
          if (typeof complete === 'function') complete.call(node);
          return;
        }
        node.style.setProperty('height', '0px');
        runAnimation(node, { height: String(height) + 'px' }, duration, function () {
          node.style.removeProperty('height');
          if (typeof complete === 'function') complete.call(node);
        });
      })(this[i]);
    }
    return this;
  };
  JQ.prototype.slideUp = function (duration, complete) {
    for (var i = 0; i < this.length; i++) {
      (function (node) {
        if (!isNode(node) || !node.style) return;
        var rect = node.getBoundingClientRect();
        var height = rect.height || parseFloat(initialStyle(node, 'height', 'height')) || 0;
        if (!height) {
          node.style.setProperty('display', 'none');
          if (typeof complete === 'function') complete.call(node);
          return;
        }
        runAnimation(node, { height: '0px' }, duration, function () {
          node.style.setProperty('height', '0px');
          node.style.setProperty('display', 'none');
          if (typeof complete === 'function') complete.call(node);
        });
      })(this[i]);
    }
    return this;
  };
  JQ.prototype.slideToggle = function (duration, complete) {
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.style) continue;
      var hidden = node.style.getPropertyValue('display') === 'none';
      this.eq(i)[hidden ? 'slideDown' : 'slideUp'](duration, complete);
    }
    return this;
  };

  function queueKey(node, name) {
    return 'n' + node._id + ':' + name;
  }
  function dequeueNode(node, name) {
    var key = queueKey(node, name);
    if (fxRunning[key]) return;
    var queue = fxQueues[key];
    if (!queue || queue.length === 0) {
      notifyFxIdle(key);
      return;
    }
    var fn = queue.shift();
    fxRunning[key] = true;
    var called = false;
    function next() {
      if (called) return;
      called = true;
      fxRunning[key] = false;
      dequeueNode(node, name);
    }
    try { fn.call(node, next); }
    catch (error) { next(); }
  }
  JQ.prototype.queue = function (name, fn) {
    if (typeof name === 'function') {
      fn = name;
      name = 'fx';
    }
    var queueName = String(name || 'fx');
    if (typeof fn !== 'function') {
      var first = this[0];
      if (!isNode(first)) return [];
      var existing = fxQueues[queueKey(first, queueName)];
      return existing ? existing.slice() : [];
    }
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var key = queueKey(this[i], queueName);
      var queue = fxQueues[key];
      if (!queue) {
        queue = [];
        fxQueues[key] = queue;
      }
      if (queue.length >= Number(CAPS.max_queue)) continue;
      var wasEmpty = queue.length === 0;
      queue.push(fn);
      if (wasEmpty) dequeueNode(this[i], queueName);
    }
    return this;
  };
  JQ.prototype.dequeue = function (name) {
    var queueName = String(name || 'fx');
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i])) dequeueNode(this[i], queueName);
    }
    return this;
  };
  JQ.prototype.delay = function (ms, name) {
    var wait = Number(ms) || 0;
    return this.queue(name || 'fx', function (next) {
      if (typeof setTimeout === 'function') setTimeout(function () { next(); }, wait);
      else next();
    });
  };
  JQ.prototype.promise = function (type, target) {
    var deferred = jQuery.Deferred();
    var queueName = String(type || 'fx');
    var collection = this;
    var nodes = [];
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i])) nodes.push(this[i]);
    }
    function pending() {
      for (var n = 0; n < nodes.length; n++) {
        var node = nodes[n];
        var qkey = queueKey(node, queueName);
        if (fxRunning[qkey]) return true;
        var queue = fxQueues[qkey];
        if (queue && queue.length > 0) return true;
        var akey = 'n' + node._id;
        if (animations[akey] && !animations[akey].done) return true;
      }
      return false;
    }
    function check() {
      if (!pending()) deferred.resolveWith(collection);
    }
    if (!pending()) {
      deferred.resolveWith(collection);
    } else {
      for (var j = 0; j < nodes.length; j++) {
        addFxWaiter(queueKey(nodes[j], queueName), check);
        addFxWaiter('n' + nodes[j]._id, check);
      }
    }
    return target && typeof target === 'object'
      ? deferred.promise(target)
      : deferred.promise();
  };

  JQ.prototype.wrap = function (wrapper) {
    for (var i = 0; i < this.length; i++) {
      (function (node) {
        if (!isNode(node) || !node.parentNode) return;
        var content;
        if (typeof wrapper === 'function') content = wrapper.call(node);
        else content = wrapper;
        var items = toNodes(content);
        if (!items.length) return;
        var element = items[0];
        if (items.length && i > 0) element = element.cloneNode(true);
        node.parentNode.insertBefore(element, node);
        var target = element;
        while (target.children && target.children.length) target = target.children[0];
        target.appendChild(node);
      })(this[i]);
    }
    return this;
  };
  JQ.prototype.wrapAll = function (wrapper) {
    if (!this.length) return this;
    var content;
    var first = this[0];
    if (typeof wrapper === 'function') wrapper = wrapper.call(first);
    content = wrapper;
    var items = toNodes(content);
    if (!items.length) return this;
    var element = items[0];
    var target = element;
    while (target.children && target.children.length) target = target.children[0];
    if (first.parentNode) first.parentNode.insertBefore(element, first);
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i])) target.appendChild(this[i]);
    }
    return this;
  };
  JQ.prototype.wrapInner = function (wrapper) {
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node)) continue;
      var content;
      if (typeof wrapper === 'function') content = wrapper.call(node);
      else content = wrapper;
      var items = toNodes(content);
      if (!items.length) continue;
      var element = items[0];
      var target = element;
      while (target.children && target.children.length) target = target.children[0];
      var kids = node.childNodes ? node.childNodes.slice() : [];
      for (var j = 0; j < kids.length; j++) target.appendChild(kids[j]);
      node.appendChild(element);
    }
    return this;
  };
  JQ.prototype.unwrap = function () {
    var seen = Object.create(null);
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentNode || !node.parentNode.parentNode) continue;
      var parent = node.parentNode;
      if (seen[parent._id]) continue;
      seen[parent._id] = true;
      var grand = parent.parentNode;
      var kids = parent.children ? parent.children.slice() : [];
      for (var j = 0; j < kids.length; j++) grand.insertBefore(kids[j], parent);
      grand.removeChild(parent);
    }
    return this;
  };

  JQ.prototype.load = function (url, data, callback) {
    if (typeof url === 'function') return this.on('load', url);
    if (typeof data === 'function') {
      callback = data;
      data = undefined;
    }
    var collection = this;
    jQuery.get(url, data, undefined, 'html').done(function (text, status, xhr) {
      for (var i = 0; i < collection.length; i++) {
        var node = collection[i];
        if (!isNode(node)) continue;
        node.innerHTML = typeof text === 'string' ? text : '';
        if (typeof callback === 'function') callback.call(node, text, status, xhr);
      }
    });
    return this;
  };

  g.$ = jQuery;
  g.jQuery = jQuery;
  g.__jawn_jquery_version = CAPS.version || jQuery.version;
})();
"#;

#[cfg(all(test, feature = "jawnjs"))]
mod tests {
    use super::JQUERY_SHIM_JS;

    #[test]
    fn jawnjs_parses_the_native_jquery_shim() {
        jawnjs::parse(JQUERY_SHIM_JS).expect("native jQuery shim parses on jawnjs");
    }
}
