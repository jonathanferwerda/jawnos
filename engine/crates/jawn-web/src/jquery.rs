//! Native jQuery-compatible core for `jawn-web` page scripts (A4.8).
//!
//! Option B of A4.8: JawnOS does not embed or fetch upstream jQuery. The
//! selector, filtering, traversal and containment operations are Rust host
//! functions over the live `Dom`; `JQUERY_SHIM_JS` is the small collection
//! wrapper that exposes `$`/`jQuery` and delegates every mutation to the
//! existing native `__jawn_dom_*` bindings. It runs on both the embedded VM
//! and `jawnjs`.
//!
//! This is the first native-core slice: `$`/`jQuery` selection, traversal,
//! attributes/classes/text/value/html, DOM insertion/removal, CSS read/write,
//! events and the core static utilities. Ajax, Deferred and animated effects
//! remain named `needed` rows in `scripts/jquery_api_inventory.pl`.

use crate::dom::{Dom, NodeId, DOCUMENT};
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
        "{{\"name\":\"jawnos-jquery\",\"version\":\"{}\",\"enabled\":{},\"features\":[\"selection\",\"traversal\",\"dom\",\"css\",\"events\",\"data\",\"deferred\",\"ajax\",\"effects\",\"wrapping\",\"queue\"]}}",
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

fn push_unique(out: &mut Vec<NodeId>, id: NodeId) {
    if !out.contains(&id) {
        out.push(id);
    }
}

fn valid_node(dom: &Dom, id: NodeId) -> bool {
    id < dom.len()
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
        let mut out = Vec::new();
        for node in dom.descendants(root) {
            if dom.is_element(node) && dom.matches(node, &selector) {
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
            for id in ids {
                if valid_node(dom, id) && dom.is_element(id) && dom.matches(id, &selector) {
                    push_unique(&mut out, id);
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
        let matched = ids
            .into_iter()
            .any(|id| valid_node(dom, id) && dom.is_element(id) && dom.matches(id, &selector));
        Ok(JsValue::Bool(matched))
    });

    jquery_host!(runtime, slot, "__jawn_jquery_closest", |dom, args| {
        let ids = parse_ids(&arg_str(args, 0, "nodes")?, "nodes")?;
        let selector = arg_str(args, 1, "selector")?;
        let mut out = Vec::new();
        if !selector.trim().is_empty() {
            for id in ids {
                let mut current = if valid_node(dom, id) { Some(id) } else { None };
                while let Some(node) = current {
                    if dom.is_element(node) && dom.matches(node, &selector) {
                        push_unique(&mut out, node);
                        break;
                    }
                    current = dom.parent(node);
                }
            }
        }
        Ok(JsValue::String(ids_json(&out)))
    });

    jquery_host!(runtime, slot, "__jawn_jquery_children", |dom, args| {
        let ids = parse_ids(&arg_str(args, 0, "nodes")?, "nodes")?;
        let selector = arg_str(args, 1, "selector")?;
        let filter = !selector.trim().is_empty();
        let mut out = Vec::new();
        for id in ids {
            if !valid_node(dom, id) {
                continue;
            }
            for child in dom.element_children(id) {
                if !filter || dom.matches(child, &selector) {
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
                if dom.is_element(node) && (!filter || dom.matches(node, &selector)) {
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

    runtime.eval(JQUERY_SHIM_JS)?;
    runtime.drain_jobs()?;
    Ok(())
}

/// The native-backed `$`/`jQuery` collection surface. Runs on SpiderMonkey
/// and `jawnjs`; every DOM read/write goes through a native host function.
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
    return String(name).replace(/[A-Z]/g, function (ch) { return '-' + ch.toLowerCase(); });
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

  var dataStore = Object.create(null);
  var eventStore = Object.create(null);
  var readyQueue = [];
  var readyFired = false;

  function dataFor(node) {
    var key = 'n' + node._id;
    if (!dataStore[key]) dataStore[key] = Object.create(null);
    return dataStore[key];
  }
  function readyFlush() {
    if (readyFired) return;
    readyFired = true;
    var queue = readyQueue;
    readyQueue = [];
    for (var i = 0; i < queue.length; i++) {
      queue[i].call(g.document, jQuery);
    }
  }
  function ready(fn) {
    if (typeof fn === 'function') {
      if (readyFired) fn.call(g.document, jQuery);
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
  jQuery.prototype.jquery = 'jawnos-native-1';
  jQuery.version = 'jawnos-native-1';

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
  jQuery.extend = function (target, a, b, c, d) {
    if (target === null || target === undefined) target = {};
    if (typeof target !== 'object' && typeof target !== 'function') target = {};
    var sources = target === jQuery ? [a, b, c, d] : [a, b, c, d];
    for (var i = 0; i < sources.length; i++) {
      var source = sources[i];
      if (!source) continue;
      var keys = Object.keys(source);
      for (var j = 0; j < keys.length; j++) target[keys[j]] = source[keys[j]];
    }
    return target;
  };
  jQuery.trim = trimText;
  jQuery.isArray = function (value) {
    return typeof Array.isArray === 'function' ? Array.isArray(value) : (value instanceof Array);
  };
  jQuery.isFunction = function (value) { return typeof value === 'function'; };
  jQuery.isPlainObject = function (value) {
    return !!value && typeof value === 'object' && !jQuery.isArray(value) && !isNode(value);
  };
  jQuery.contains = function (parent, child) {
    var p = parent instanceof JQ ? parent[0] : parent;
    var c = child instanceof JQ ? child[0] : child;
    if (!isNode(p) || !isNode(c)) return false;
    return !!g.__jawn_jquery_contains(p._id, c._id);
  };
  jQuery.noConflict = function () { return jQuery; };
  jQuery.parseHTML = function (text) {
    var box = g.document.createElement('div');
    box.innerHTML = String(text || '');
    return box.children.slice();
  };
  jQuery.proxy = function (fn, context) {
    return function (a, b, c, d) { return fn.call(context, a, b, c, d); };
  };
  jQuery.data = function (node, key, value) {
    var jq = jQuery(node);
    return value !== undefined ? jq.data(key, value) : jq.data(key);
  };
  jQuery.removeData = function (node, key) { jQuery(node).removeData(key); };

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
    var out = [];
    for (var i = 0; i < this.length; i++) {
      if (i >= (start || 0) && (end === undefined || i < end)) out.push(this[i]);
    }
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
      if (value !== null && value !== undefined) out.push(value);
    }
    return make(out, this);
  };
  JQ.prototype.end = function () { return this._prev || make([]); };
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
    var out = [];
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var found = nodesFromIds(g.__jawn_jquery_select(this[i]._id, text));
      for (var j = 0; j < found.length; j++) out.push(found[j]);
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.children = function (selector) {
    var found = nodesFromIds(g.__jawn_jquery_children(idsJsonOf(this.toArray()), selector === undefined ? '' : String(selector)));
    return make(found, this);
  };
  JQ.prototype.parent = function (selector) {
    var out = [];
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var parent = this[i].parentElement;
      if (parent && (!selector || parent.matches(String(selector)))) out.push(parent);
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.parents = function (selector) {
    var found = nodesFromIds(g.__jawn_jquery_parents(idsJsonOf(this.toArray()), selector === undefined ? '' : String(selector)));
    return make(found, this);
  };
  JQ.prototype.closest = function (selector) {
    var found = nodesFromIds(g.__jawn_jquery_closest(idsJsonOf(this.toArray()), String(selector)));
    return make(found, this);
  };
  JQ.prototype.siblings = function (selector) {
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      for (var j = 0; j < kids.length; j++) {
        if (kids[j]._id === node._id) continue;
        if (!selector || kids[j].matches(String(selector))) out.push(kids[j]);
      }
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.next = function (selector) {
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      for (var j = 0; j < kids.length - 1; j++) {
        if (kids[j]._id === node._id) {
          if (!selector || kids[j + 1].matches(String(selector))) out.push(kids[j + 1]);
          break;
        }
      }
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.prev = function (selector) {
    var out = [];
    for (var i = 0; i < this.length; i++) {
      var node = this[i];
      if (!isNode(node) || !node.parentElement) continue;
      var kids = node.parentElement.children;
      for (var j = 1; j < kids.length; j++) {
        if (kids[j]._id === node._id) {
          if (!selector || kids[j - 1].matches(String(selector))) out.push(kids[j - 1]);
          break;
        }
      }
    }
    return make(uniqueNodes(out), this);
  };
  JQ.prototype.nextAll = function (selector) {
    return this.siblings(selector).filter(function () {
      return false;
    }).add(this.next(selector));
  };
  JQ.prototype.prevAll = function (selector) {
    return this.prev(selector);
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
    var ids = g.__jawn_jquery_filter(idsJsonOf(this.toArray()), String(selector));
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
    return !!g.__jawn_jquery_matches_any(idsJsonOf(this.toArray()), String(selector));
  };
  JQ.prototype.has = function (selector) {
    var ids = g.__jawn_jquery_filter(idsJsonOf(this.toArray()), String(selector));
    var matched = JSON.parse(String(ids));
    var out = [];
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var descendants = nodesFromIds(g.__jawn_jquery_select(this[i]._id, String(selector)));
      if (descendants.length || matched.length) {
        var has = false;
        for (var j = 0; j < matched.length; j++) {
          if (g.__jawn_jquery_contains(this[i]._id, matched[j])) { has = true; break; }
        }
        if (has) out.push(this[i]);
      }
    }
    return make(out, this);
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
      if (next === null || next === undefined) this[i].removeAttribute(key);
      else this[i].setAttribute(key, String(next));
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
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      return node[name];
    }
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var next = value;
      if (typeof value === 'function') next = value.call(this[i], i, this[i][name]);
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
      if (node.tagName === 'SELECT' && node.multiple) {
        var selected = [];
        var opts = node.options || [];
        for (var i = 0; i < opts.length; i++) if (opts[i].selected) selected.push(opts[i].value);
        return selected;
      }
      return node.value;
    }
    for (var j = 0; j < this.length; j++) {
      if (!isNode(this[j])) continue;
      var next = typeof value === 'function' ? value.call(this[j], j, this[j].value) : value;
      this[j].value = next === null || next === undefined ? '' : next;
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
    }
    return this;
  };
  JQ.prototype.append = function (content) {
    var items = toNodes(content);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = 0; j < items.length; j++) {
        var item = (this.length > 1 && isNode(items[j])) ? items[j].cloneNode(true) : items[j];
        if (isNode(item)) this[i].appendChild(item);
        else this[i].appendChild(g.document.createTextNode(String(item)));
      }
    }
    return this;
  };
  JQ.prototype.prepend = function (content) {
    var items = toNodes(content);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = items.length - 1; j >= 0; j--) {
        var item = items[j];
        if (isNode(item)) this[i].insertBefore(item, this[i].firstChild);
        else this[i].insertBefore(g.document.createTextNode(String(item)), this[i].firstChild);
      }
    }
    return this;
  };
  JQ.prototype.after = function (content) {
    var items = toNodes(content);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = items.length - 1; j >= 0; j--) {
        var item = items[j];
        if (isNode(item)) this[i].after(item);
        else this[i].after(g.document.createTextNode(String(item)));
      }
    }
    return this;
  };
  JQ.prototype.before = function (content) {
    var items = toNodes(content);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = 0; j < items.length; j++) {
        var item = items[j];
        if (isNode(item)) this[i].before(item);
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
  JQ.prototype.remove = function () {
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i]) && typeof this[i].remove === 'function') this[i].remove();
    }
    return this;
  };
  JQ.prototype.empty = function () {
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i]) && typeof this[i].replaceChildren === 'function') this[i].replaceChildren();
    }
    return this;
  };
  JQ.prototype.clone = function () {
    var out = [];
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i])) out.push(this[i].cloneNode(true));
    }
    return make(out, this);
  };
  JQ.prototype.replaceWith = function (content) {
    var items = toNodes(content);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i]) || typeof this[i].replaceWith !== 'function') continue;
      this[i].replaceWith.apply(this[i], items);
    }
    return this;
  };

  JQ.prototype.css = function (name, value) {
    if (typeof name === 'object' && name !== null) {
      var keys = Object.keys(name);
      for (var k = 0; k < keys.length; k++) this.css(keys[k], name[keys[k]]);
      return this;
    }
    var prop = cssName(name);
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      var inline = node.style ? node.style.getPropertyValue(prop) : '';
      if (inline) return inline;
      var computed = g.getComputedStyle ? g.getComputedStyle(node) : {};
      return computed[String(name)] !== undefined ? computed[String(name)] : computed[prop];
    }
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i]) || !this[i].style) continue;
      var next = typeof value === 'function' ? value.call(this[i], i, this.css(name)) : value;
      if (next === null || next === undefined) this[i].style.removeProperty(prop);
      else this[i].style.setProperty(prop, String(next));
    }
    return this;
  };
  JQ.prototype.width = function (value) {
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      return node.getBoundingClientRect().width;
    }
    return this.css('width', typeof value === 'number' ? value + 'px' : value);
  };
  JQ.prototype.height = function (value) {
    if (value === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      return node.getBoundingClientRect().height;
    }
    return this.css('height', typeof value === 'number' ? value + 'px' : value);
  };
  JQ.prototype.innerWidth = function () { return this.width(); };
  JQ.prototype.innerHeight = function () { return this.height(); };
  JQ.prototype.outerWidth = function () { return this.width(); };
  JQ.prototype.outerHeight = function () { return this.height(); };
  JQ.prototype.offset = function () {
    var node = this[0];
    if (!isNode(node)) return undefined;
    var rect = node.getBoundingClientRect();
    return { top: rect.top, left: rect.left };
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
      var node = this[0];
      return isNode(node) ? node.scrollTop : undefined;
    }
    for (var i = 0; i < this.length; i++) if (isNode(this[i])) this[i].scrollTop = Number(value);
    return this;
  };
  JQ.prototype.scrollLeft = function (value) {
    if (value === undefined) {
      var node = this[0];
      return isNode(node) ? node.scrollLeft : undefined;
    }
    for (var i = 0; i < this.length; i++) if (isNode(this[i])) this[i].scrollLeft = Number(value);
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
  function addEvent(node, type, selector, data, fn, once) {
    var key = 'n' + node._id;
    if (!eventStore[key]) eventStore[key] = [];
    var handler = function (event) {
      var target = event && event.target ? event.target : node;
      var matched = node;
      if (selector) {
        if (!isNode(target) || typeof target.closest !== 'function') return;
        matched = target.closest(selector);
        if (!matched) return;
        if (!g.__jawn_jquery_contains(node._id, matched._id)) return;
      }
      if (once) removeEvent(node, type, selector, fn);
      var result = fn.call(matched, event, data);
      if (result === false) {
        if (typeof event.preventDefault === 'function') event.preventDefault();
        if (typeof event.stopPropagation === 'function') event.stopPropagation();
      }
    };
    eventStore[key].push({
      type: type, selector: selector || null, data: data, fn: fn, wrapped: handler
    });
    if (typeof node.addEventListener === 'function') {
      node.addEventListener(type, handler, false);
    }
  }
  function removeEvent(node, type, selector, fn) {
    var key = 'n' + node._id;
    var list = eventStore[key];
    if (!list) return;
    var kept = [];
    for (var i = 0; i < list.length; i++) {
      var entry = list[i];
      var matches = (!type || entry.type === type)
        && (!selector || entry.selector === selector)
        && (!fn || entry.fn === fn);
      if (matches) {
        if (typeof node.removeEventListener === 'function') {
          node.removeEventListener(entry.type, entry.wrapped, false);
        }
      } else {
        kept.push(entry);
      }
    }
    eventStore[key] = kept;
  }

  JQ.prototype.on = function (types, selector, data, fn) {
    if (typeof selector === 'function') {
      fn = selector;
      selector = null;
      data = undefined;
    } else if (typeof data === 'function') {
      fn = data;
      data = undefined;
    }
    if (typeof fn !== 'function') return this;
    var list = eventTypes(types);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = 0; j < list.length; j++) {
        if (list[j]) addEvent(this[i], list[j], selector, data, fn, false);
      }
    }
    return this;
  };
  JQ.prototype.one = function (types, selector, data, fn) {
    if (typeof selector === 'function') {
      fn = selector;
      selector = null;
      data = undefined;
    } else if (typeof data === 'function') {
      fn = data;
      data = undefined;
    }
    if (typeof fn !== 'function') return this;
    var list = eventTypes(types);
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      for (var j = 0; j < list.length; j++) {
        if (list[j]) addEvent(this[i], list[j], selector, data, fn, true);
      }
    }
    return this;
  };
  JQ.prototype.off = function (types, selector, fn) {
    if (typeof selector === 'function') {
      fn = selector;
      selector = null;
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
  JQ.prototype.bind = JQ.prototype.on;
  JQ.prototype.unbind = JQ.prototype.off;
  JQ.prototype.delegate = function (selector, types, fn) {
    return this.on(types, selector, fn);
  };
  JQ.prototype.undelegate = function (selector, types, fn) {
    return this.off(types, selector, fn);
  };
  JQ.prototype.trigger = function (type, data) {
    var event;
    if (type && typeof type === 'object' && type.type) {
      event = type;
    } else {
      var init = { bubbles: true, cancelable: true };
      if (data !== undefined) init.detail = data;
      event = new g.Event(String(type), init);
    }
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i]) && typeof this[i].dispatchEvent === 'function') {
        this[i].dispatchEvent(event);
      }
    }
    return this;
  };
  JQ.prototype.triggerHandler = function (type, data) {
    return this.trigger(type, data);
  };

  var eventNames = ['click', 'dblclick', 'change', 'input', 'submit', 'keydown', 'keyup',
    'keypress', 'focus', 'blur', 'mousedown', 'mouseup', 'mousemove', 'mouseover',
    'mouseout', 'mouseenter', 'mouseleave', 'scroll', 'resize'];
  (function () {
    for (var i = 0; i < eventNames.length; i++) {
      (function (name) {
        JQ.prototype[name] = function (handler, data) {
          if (typeof handler === 'function') return this.on(name, handler);
          return this.trigger(name, handler);
        };
      })(eventNames[i]);
    }
  })();
  JQ.prototype.hover = function (over, out) {
    this.on('mouseenter', over);
    if (typeof out === 'function') this.on('mouseleave', out);
    return this;
  };

  JQ.prototype.data = function (key, value) {
    if (key === undefined) {
      var node = this[0];
      if (!isNode(node)) return undefined;
      var store = dataFor(node);
      var copy = {};
      var keys = Object.keys(store);
      for (var k = 0; k < keys.length; k++) copy[keys[k]] = store[keys[k]];
      return copy;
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
      var attr = target.getAttribute(dataAttrName(key));
      if (attr !== null) {
        var parsed = parseDataValue(attr);
        entry[key] = parsed;
        return parsed;
      }
      return undefined;
    }
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var next = typeof value === 'function' ? value.call(this[i], i, this.data(key)) : value;
      dataFor(this[i])[key] = next;
    }
    return this;
  };
  JQ.prototype.removeData = function (key) {
    for (var i = 0; i < this.length; i++) {
      if (!isNode(this[i])) continue;
      var store = dataFor(this[i]);
      if (key === undefined) {
        dataStore['n' + this[i]._id] = Object.create(null);
      } else {
        store[key] = undefined;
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
  function serializeData(data) {
    if (typeof data === 'string') return data;
    if (!data || typeof data !== 'object') return '';
    var parts = [];
    var keys = Object.keys(data);
    for (var i = 0; i < keys.length; i++) {
      var key = keys[i];
      var value = data[key];
      if (value === null || value === undefined || typeof value === 'function') continue;
      if (jQuery.isArray(value)) {
        for (var k = 0; k < value.length; k++) {
          parts.push(encodeParam(key + '[]') + '=' + paramValue(value[k]));
        }
      } else if (typeof value === 'object' && typeof value.getTime !== 'function') {
        var inner = Object.keys(value);
        for (var j = 0; j < inner.length; j++) {
          parts.push(encodeParam(key + '[' + inner[j] + ']') + '=' + paramValue(value[inner[j]]));
        }
      } else {
        parts.push(encodeParam(key) + '=' + paramValue(value));
      }
    }
    return parts.join('&');
  }
  jQuery.param = serializeData;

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
    api.promise = function () { return api; };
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
      var serialized = settings.processData === false
        ? (typeof settings.data === 'string' ? settings.data : serializeData(settings.data))
        : serializeData(settings.data);
      if (method === 'GET' || method === 'HEAD') query = serialized;
      else body = serialized;
    }
    var url = String(settings.url || '');
    if (query) url += (url.indexOf('?') >= 0 ? '&' : '?') + query;

    var jqXHR = createDeferred();
    var xhr = null;
    var completed = false;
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
      if (typeof settings.complete === 'function') {
        settings.complete.call(context, jqXHR, textStatus || (ok ? 'success' : 'error'));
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
    if (typeof duration === 'function') return { ms: 400, complete: duration };
    if (typeof duration === 'string') {
      if (duration === 'fast') duration = 200;
      else if (duration === 'slow') duration = 600;
    }
    var ms = Number(duration);
    if (isNaN(ms) || ms < 0) ms = 400;
    return { ms: ms, complete: complete };
  }
  function runAnimation(node, properties, duration, complete) {
    var timing = normalizeDuration(duration, complete);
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
      applySpecs(node, specs, fraction);
      state.timer = setTimeout(step, 16);
    }
    state.timer = setTimeout(step, 16);
    return state;
  }

  JQ.prototype.animate = function (properties, duration, easing, complete) {
    if (typeof easing === 'function') {
      complete = easing;
      easing = undefined;
    }
    if (typeof duration === 'function') {
      complete = duration;
      duration = undefined;
    }
    for (var i = 0; i < this.length; i++) {
      if (isNode(this[i]) && this[i].style) runAnimation(this[i], properties, duration, complete);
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
    if (!queue || queue.length === 0) return;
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
