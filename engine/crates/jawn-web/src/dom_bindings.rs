//! DOM/window bindings for `jawn-web` page script.
//!
//! The live `Dom` is exposed through `__jawn_dom_*` host functions on the
//! `JsRuntime` seam; `DOM_SHIM_JS` builds `document`, element/node wrappers,
//! `window.location`, `Event`/`CustomEvent` and event listeners on top of them.
//! The host functions are scoped: `install_dom_host_functions` links them to a
//! borrowed `&mut Dom` and the returned guard clears that link on drop, so a
//! runtime that outlives the page call cannot touch a stale DOM.
//!
//! `Page::run_scripts_for_url_with_dom` / `Page::run_scripts_with_dom` install
//! the bindings and run the page's scripts in one call; the host mutates the
//! live DOM synchronously and `SceneCache`/`Page::frame` pick up the result.

use std::sync::{Arc, Mutex};

use crate::dom::{Dom, NodeId, NodeKind};
use crate::runtime::{JsError, JsRuntime, JsValue};

/// JavaScript that installs `document`, node/element wrappers, `window` and
/// `Event`/`CustomEvent` over the `__jawn_dom_*` host functions.
pub const DOM_SHIM_JS: &str = r#"
(function () {
  var DOCUMENT = __jawn_dom_document();
  var wrappers = Object.create(null);
  var listeners = Object.create(null);

  function kindOf(id) { return String(__jawn_dom_kind(id)); }

  function wrap(id) {
    var n = Number(id);
    if (!isFinite(n) || n < 0) return null;
    id = Math.floor(n);
    if (wrappers[id]) return wrappers[id];
    var node = {
      _id: id,
      get nodeType() {
        var kind = kindOf(id);
        if (kind === 'element') return 1;
        if (kind === 'text') return 3;
        if (kind === 'comment') return 8;
        if (kind === 'document') return 9;
        return 0;
      },
      get tagName() {
        var tag = __jawn_dom_tag(id);
        return tag === null || tag === undefined ? '' : String(tag).toUpperCase();
      },
      get nodeName() {
        var kind = kindOf(id);
        if (kind === 'element') return this.tagName;
        if (kind === 'text') return '#text';
        if (kind === 'comment') return '#comment';
        if (kind === 'document') return '#document';
        return '';
      },
      get id() {
        var value = __jawn_dom_get_attr(id, 'id');
        return value === null || value === undefined ? '' : String(value);
      },
      set id(value) { __jawn_dom_set_attr(id, 'id', String(value)); },
      get className() {
        var value = __jawn_dom_get_attr(id, 'class');
        return value === null || value === undefined ? '' : String(value);
      },
      set className(value) { __jawn_dom_set_attr(id, 'class', String(value)); },
      get classList() { return classListFor(id); },
      get dataset() { return datasetFor(id); },
      get style() { return styleFor(id); },
      get textContent() { return String(__jawn_dom_text_content(id)); },
      set textContent(value) { __jawn_dom_set_text_content(id, String(value)); },
      get innerHTML() { return String(__jawn_dom_inner_html(id)); },
      set innerHTML(value) { __jawn_dom_set_inner_html(id, String(value)); },
      get outerHTML() { return String(__jawn_dom_outer_html(id)); },
      get parentNode() { return wrap(__jawn_dom_parent(id)); },
      get parentElement() {
        var parent = Number(__jawn_dom_parent(id));
        if (!isFinite(parent) || parent < 0 || kindOf(parent) !== 'element') return null;
        return wrap(parent);
      },
      get children() {
        return JSON.parse(String(__jawn_dom_element_children(id))).map(wrap);
      },
      get childNodes() {
        return JSON.parse(String(__jawn_dom_children(id))).map(wrap);
      },
      get firstChild() {
        var count = Number(__jawn_dom_child_count(id));
        return count > 0 ? wrap(__jawn_dom_child(id, 0)) : null;
      },
      get lastChild() {
        var count = Number(__jawn_dom_child_count(id));
        return count > 0 ? wrap(__jawn_dom_child(id, count - 1)) : null;
      },
      getAttribute: function (name) {
        var value = __jawn_dom_get_attr(id, String(name));
        return value === null || value === undefined ? null : String(value);
      },
      setAttribute: function (name, value) {
        __jawn_dom_set_attr(id, String(name), String(value));
      },
      removeAttribute: function (name) { __jawn_dom_remove_attr(id, String(name)); },
      hasAttribute: function (name) { return !!__jawn_dom_has_attr(id, String(name)); },
      appendChild: function (child) { __jawn_dom_append_child(id, child._id); return child; },
      insertBefore: function (child, reference) {
        __jawn_dom_insert_before(id, child._id, reference ? reference._id : -1);
        return child;
      },
      removeChild: function (child) { __jawn_dom_remove_child(id, child._id); return child; },
      remove: function () { __jawn_dom_remove(id); },
      cloneNode: function (deep) { return wrap(__jawn_dom_clone_node(id, !!deep)); },
      matches: function (selector) { return !!__jawn_dom_matches(id, String(selector)); },
      closest: function (selector) {
        return wrap(__jawn_dom_closest(id, String(selector)));
      },
      querySelector: function (selector) {
        return wrap(__jawn_dom_query_selector(id, String(selector)));
      },
      querySelectorAll: function (selector) {
        return JSON.parse(String(__jawn_dom_query_selector_all(id, String(selector)))).map(wrap);
      },
      getElementsByTagName: function (tag) {
        return JSON.parse(String(__jawn_dom_elements_by_tag_name(id, String(tag)))).map(wrap);
      },
      getElementsByClassName: function (classes) {
        return JSON.parse(String(__jawn_dom_elements_by_class_name(id, String(classes)))).map(wrap);
      },
      getElementById: function (wanted) {
        return wrap(__jawn_dom_get_element_by_id(id, String(wanted)));
      },
      addEventListener: function (type, listener, options) {
        if (typeof listener !== 'function') return;
        var capture = typeof options === 'boolean' ? options : !!(options && options.capture);
        var once = !!(options && options.once);
        var key = id + ':' + String(type).toLowerCase();
        var list = listeners[key] || (listeners[key] = []);
        list.push({ fn: listener, capture: capture, once: once });
      },
      removeEventListener: function (type, listener, options) {
        var capture = typeof options === 'boolean' ? options : !!(options && options.capture);
        var key = id + ':' + String(type).toLowerCase();
        var list = listeners[key];
        if (!list) return;
        listeners[key] = list.filter(function (entry) {
          return entry.fn !== listener || entry.capture !== capture;
        });
      },
      dispatchEvent: function (event) { return dispatch(id, event); },
      click: function () {
        return this.dispatchEvent(new Event('click', { bubbles: true, cancelable: true }));
      },
      get name() {
        var value = __jawn_dom_get_attr(id, 'name');
        return value === null || value === undefined ? '' : String(value);
      },
      get type() {
        var value = __jawn_dom_get_attr(id, 'type');
        if (value !== null && value !== undefined) return String(value);
        return this.tagName === 'INPUT' ? 'text' : '';
      },
      get value() { return String(__jawn_dom_value(id)); },
      set value(value) { __jawn_dom_set_value(id, String(value)); },
      get checked() { return !!__jawn_dom_checked(id); },
      set checked(value) { __jawn_dom_set_checked(id, !!value); },
      get disabled() { return !!__jawn_dom_disabled(id); },
      set disabled(value) { __jawn_dom_set_disabled(id, !!value); },
      get form() { return wrap(__jawn_dom_form_owner(id)); },
      get elements() {
        if (this.tagName !== 'FORM') return [];
        return JSON.parse(String(__jawn_dom_form_elements(id))).map(wrap);
      },
      focus: function () {
        if (__jawn_dom_focus(id)) this.dispatchEvent(new Event('focus'));
      },
      blur: function () {
        if (__jawn_dom_blur(id)) this.dispatchEvent(new Event('blur'));
      }
    };
    wrappers[id] = node;
    return node;
  }

  function classListFor(id) {
    function tokens() { return JSON.parse(String(__jawn_dom_class_list(id))); }
    function join(list) { __jawn_dom_set_attr(id, 'class', list.join(' ')); }
    return {
      get length() { return tokens().length; },
      get value() {
        var value = __jawn_dom_get_attr(id, 'class');
        return value === null || value === undefined ? '' : String(value);
      },
      set value(value) { __jawn_dom_set_attr(id, 'class', String(value)); },
      item: function (index) {
        var list = tokens();
        return index >= 0 && index < list.length ? list[index] : null;
      },
      contains: function (name) { return !!__jawn_dom_has_class(id, String(name)); },
      add: function () {
        var list = tokens();
        for (var i = 0; i < arguments.length; i++) {
          var name = String(arguments[i]).trim();
          if (name && list.indexOf(name) < 0) list.push(name);
        }
        join(list);
      },
      remove: function () {
        var drop = [];
        for (var i = 0; i < arguments.length; i++) drop.push(String(arguments[i]).trim());
        join(tokens().filter(function (token) { return drop.indexOf(token) < 0; }));
      },
      toggle: function (name, force) {
        var key = String(name).trim();
        if (!key) return false;
        if (arguments.length > 1) return !!__jawn_dom_toggle_class(id, key, !!force);
        return !!__jawn_dom_toggle_class(id, key);
      },
      replace: function (oldName, newName) {
        var list = tokens();
        var at = list.indexOf(String(oldName));
        if (at < 0) return false;
        list[at] = String(newName);
        join(list);
        return true;
      },
      toString: function () { return this.value; }
    };
  }

  function dataAttrFromKey(key) {
    return 'data-' + String(key).replace(/[A-Z]/g, function (ch) {
      return '-' + ch.toLowerCase();
    });
  }

  function keyFromDataAttr(attr) {
    return String(attr).slice(5).replace(/-([a-z])/g, function (_, ch) {
      return ch.toUpperCase();
    });
  }

  function datasetFor(id) {
    var target = {};
    var attrs = JSON.parse(String(__jawn_dom_attr_names(id)));
    for (var i = 0; i < attrs.length; i++) {
      if (attrs[i].indexOf('data-') !== 0) continue;
      (function (name) {
        Object.defineProperty(target, keyFromDataAttr(name), {
          get: function () {
            var value = __jawn_dom_get_attr(id, name);
            return value === null || value === undefined ? undefined : String(value);
          },
          set: function (value) { __jawn_dom_set_attr(id, name, String(value)); },
          enumerable: true,
          configurable: true
        });
      })(attrs[i]);
    }
    if (typeof Proxy !== 'function') return target;
    return new Proxy(target, {
      get: function (t, key) {
        if (key in t || typeof key === 'symbol') return t[key];
        var value = __jawn_dom_get_attr(id, dataAttrFromKey(key));
        return value === null || value === undefined ? undefined : String(value);
      },
      set: function (t, key, value) {
        if (key in t && !(dataAttrFromKey(key) && __jawn_dom_has_attr(id, dataAttrFromKey(key)))) {
          t[key] = value;
          return true;
        }
        __jawn_dom_set_attr(id, dataAttrFromKey(key), String(value));
        return true;
      },
      has: function (t, key) {
        return key in t || !!__jawn_dom_has_attr(id, dataAttrFromKey(key));
      },
      deleteProperty: function (t, key) {
        if (key in t) delete t[key];
        __jawn_dom_remove_attr(id, dataAttrFromKey(key));
        return true;
      },
      ownKeys: function () {
        return JSON.parse(String(__jawn_dom_attr_names(id)))
          .filter(function (name) { return name.indexOf('data-') === 0; })
          .map(keyFromDataAttr);
      },
      getOwnPropertyDescriptor: function (t, key) {
        if (key in t) return Object.getOwnPropertyDescriptor(t, key);
        var value = __jawn_dom_get_attr(id, dataAttrFromKey(key));
        if (value === null || value === undefined) return undefined;
        return { value: String(value), writable: true, enumerable: true, configurable: true };
      }
    });
  }

  function parseStyleText(text) {
    var entries = [];
    var parts = String(text || '').split(';');
    for (var i = 0; i < parts.length; i++) {
      var part = parts[i].trim();
      if (!part) continue;
      var at = part.indexOf(':');
      if (at < 0) continue;
      var name = part.slice(0, at).trim();
      var value = part.slice(at + 1).trim();
      if (name && value) entries.push({ name: name, value: value });
    }
    return entries;
  }

  function serializeStyle(entries) {
    return entries.map(function (entry) {
      return entry.name + ': ' + entry.value;
    }).join('; ');
  }

  function styleFor(id) {
    function entries() {
      var raw = __jawn_dom_get_attr(id, 'style');
      return parseStyleText(raw === null || raw === undefined ? '' : String(raw));
    }
    function store(list) {
      if (list.length) __jawn_dom_set_attr(id, 'style', serializeStyle(list));
      else if (__jawn_dom_has_attr(id, 'style')) __jawn_dom_remove_attr(id, 'style');
    }
    function find(list, name) {
      var lower = String(name).trim().toLowerCase();
      for (var i = 0; i < list.length; i++) {
        if (list[i].name.toLowerCase() === lower) return i;
      }
      return -1;
    }
    var api = {
      get cssText() {
        var value = __jawn_dom_get_attr(id, 'style');
        return value === null || value === undefined ? '' : String(value);
      },
      set cssText(value) { __jawn_dom_set_attr(id, 'style', String(value)); },
      getPropertyValue: function (name) {
        var list = entries();
        var at = find(list, name);
        return at < 0 ? '' : list[at].value;
      },
      setProperty: function (name, value, priority) {
        var key = String(name).trim().toLowerCase();
        if (!key) return;
        var list = entries();
        var at = find(list, key);
        var text = value === null || value === undefined ? '' : String(value).trim();
        if (!text) {
          if (at >= 0) list.splice(at, 1);
          store(list);
          return;
        }
        if (priority && String(priority).toLowerCase() === 'important'
            && text.toLowerCase().indexOf('!important') < 0) {
          text += ' !important';
        }
        if (at >= 0) list[at] = { name: key, value: text };
        else list.push({ name: key, value: text });
        store(list);
      },
      removeProperty: function (name) {
        var list = entries();
        var at = find(list, name);
        if (at < 0) return '';
        var old = list[at].value;
        list.splice(at, 1);
        store(list);
        return old;
      },
      toString: function () { return this.cssText; }
    };
    if (typeof Proxy !== 'function') return api;
    return new Proxy(api, {
      get: function (target, prop) {
        if (prop in target || typeof prop === 'symbol') return target[prop];
        return target.getPropertyValue(String(prop));
      },
      set: function (target, prop, value) {
        if (prop in target || typeof prop === 'symbol') {
          target[prop] = value;
          return true;
        }
        target.setProperty(String(prop), value);
        return true;
      }
    });
  }

  function Event(type, init) {
    init = init || {};
    this.type = String(type);
    this.bubbles = init.bubbles === true;
    this.cancelable = init.cancelable === true;
    this.detail = init.detail;
    this.defaultPrevented = false;
    this.target = null;
    this.currentTarget = null;
    this._stopped = false;
    this._immediate = false;
  }
  Event.prototype.preventDefault = function () {
    if (this.cancelable) this.defaultPrevented = true;
  };
  Event.prototype.stopPropagation = function () { this._stopped = true; };
  Event.prototype.stopImmediatePropagation = function () {
    this._stopped = true;
    this._immediate = true;
  };

  function CustomEvent(type, init) {
    init = init || {};
    Event.call(this, type, init);
    this.detail = init.detail;
  }
  CustomEvent.prototype = Object.create(Event.prototype);
  CustomEvent.prototype.constructor = CustomEvent;

  function invoke(nodeId, event, phase) {
    var key = nodeId + ':' + event.type.toLowerCase();
    var list = (listeners[key] || []).slice();
    event.currentTarget = wrap(nodeId);
    for (var i = 0; i < list.length; i++) {
      var entry = list[i];
      if (phase === 'capture' && !entry.capture) continue;
      if (phase === 'bubble' && entry.capture) continue;
      if (entry.once) {
        var current = listeners[key];
        if (current) {
          listeners[key] = current.filter(function (other) { return other !== entry; });
        }
      }
      entry.fn.call(wrap(nodeId), event);
      if (event._immediate) break;
    }
  }

  function dispatch(targetId, event) {
    if (!event || typeof event !== 'object') event = new Event(String(event));
    if (typeof event.type !== 'string') event.type = String(event.type || '');
    event.target = wrap(targetId);
    event.currentTarget = null;
    event.defaultPrevented = false;
    event._stopped = false;
    event._immediate = false;
    if (typeof event.preventDefault !== 'function') {
      event.preventDefault = function () { if (event.cancelable) event.defaultPrevented = true; };
    }
    if (typeof event.stopPropagation !== 'function') {
      event.stopPropagation = function () { event._stopped = true; };
    }
    var path = [];
    var current = Number(targetId);
    while (isFinite(current) && current >= 0) {
      path.push(current);
      current = Number(__jawn_dom_parent(current));
    }
    for (var i = path.length - 1; i > 0; i--) {
      invoke(path[i], event, 'capture');
      if (event._stopped) break;
    }
    if (!event._stopped) invoke(path[0], event, 'target');
    if (!event._stopped && event.bubbles === true) {
      for (var j = 1; j < path.length; j++) {
        invoke(path[j], event, 'bubble');
        if (event._stopped) break;
      }
    }
    return !event.defaultPrevented;
  }

  var document = wrap(DOCUMENT);
  document.createElement = function (tag) { return wrap(__jawn_dom_create_element(String(tag))); };
  document.createTextNode = function (text) { return wrap(__jawn_dom_create_text(String(text))); };
  document.createComment = function (text) { return wrap(__jawn_dom_create_comment(String(text))); };
  Object.defineProperty(document, 'documentElement', {
    get: function () { return wrap(__jawn_dom_document_element()); },
    enumerable: true
  });
  Object.defineProperty(document, 'head', {
    get: function () { return wrap(__jawn_dom_head()); },
    enumerable: true
  });
  Object.defineProperty(document, 'body', {
    get: function () { return wrap(__jawn_dom_body()); },
    enumerable: true
  });
  Object.defineProperty(document, 'title', {
    get: function () { return String(__jawn_dom_title()); },
    set: function (value) { __jawn_dom_set_title(String(value)); },
    enumerable: true
  });
  Object.defineProperty(document, 'activeElement', {
    get: function () { return wrap(__jawn_dom_active_element()); },
    enumerable: true
  });

  var location = JSON.parse(String(__jawn_dom_location()));
  globalThis.window = globalThis;
  globalThis.self = globalThis;
  globalThis.document = document;
  globalThis.location = location;
  globalThis.Event = Event;
  globalThis.CustomEvent = CustomEvent;
  globalThis.window.document = document;
  globalThis.window.location = location;
})();
"#;

/// Links host functions to a live `Dom` for the duration of a script turn.
#[derive(Clone)]
struct DomSlot {
    pointer: Arc<Mutex<Option<usize>>>,
}

impl DomSlot {
    fn new(dom: &mut Dom) -> DomSlot {
        DomSlot {
            pointer: Arc::new(Mutex::new(Some((dom as *mut Dom) as usize))),
        }
    }

    fn clear(&self) {
        if let Ok(mut pointer) = self.pointer.lock() {
            *pointer = None;
        }
    }

    fn with_dom<R>(
        &self,
        action: impl FnOnce(&mut Dom) -> Result<R, JsError>,
    ) -> Result<R, JsError> {
        let pointer = self
            .pointer
            .lock()
            .map_err(|_| JsError::new("DOM binding lock poisoned"))?;
        let address = pointer
            .as_ref()
            .copied()
            .ok_or_else(|| JsError::new("DOM binding scope ended"))?;
        if address == 0 {
            return Err(JsError::new("DOM binding scope ended"));
        }
        let dom = unsafe { &mut *(address as *mut Dom) };
        action(dom)
    }
}

/// Clears the DOM link when the script turn ends (including on an error).
pub(crate) struct DomBindingGuard {
    slot: DomSlot,
}

impl Drop for DomBindingGuard {
    fn drop(&mut self) {
        self.slot.clear();
    }
}

fn arg_str(args: &[JsValue], index: usize, what: &str) -> Result<String, JsError> {
    args.get(index)
        .and_then(JsValue::as_str)
        .map(|value| value.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

fn arg_id(args: &[JsValue], index: usize, what: &str) -> Result<NodeId, JsError> {
    let number = args
        .get(index)
        .and_then(JsValue::as_f64)
        .ok_or_else(|| JsError::new(format!("{what} must be a node id")))?;
    if !number.is_finite() || number < 0.0 || number.fract() != 0.0 {
        return Err(JsError::new(format!("{what} must be a non-negative node id")));
    }
    Ok(number as NodeId)
}

fn arg_optional_id(args: &[JsValue], index: usize, what: &str) -> Result<Option<NodeId>, JsError> {
    match args.get(index) {
        None | Some(JsValue::Null) | Some(JsValue::Undefined) => Ok(None),
        Some(JsValue::Number(number)) if *number < 0.0 => Ok(None),
        Some(_) => arg_id(args, index, what).map(Some),
    }
}

fn arg_bool(args: &[JsValue], index: usize) -> bool {
    match args.get(index) {
        Some(JsValue::Bool(flag)) => *flag,
        Some(JsValue::Number(number)) => *number != 0.0,
        Some(JsValue::String(text)) => !text.is_empty() && text != "false" && text != "0",
        _ => false,
    }
}

fn node_id_or_none(node: Option<NodeId>) -> JsValue {
    match node {
        Some(id) => JsValue::Number(id as f64),
        None => JsValue::Number(-1.0),
    }
}

fn ids_json(ids: &[NodeId]) -> String {
    let mut out = String::from("[");
    for (index, id) in ids.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str(&id.to_string());
    }
    out.push(']');
    out
}

fn push_json_string(out: &mut String, value: &str) {
    out.push('"');
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if (ch as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", ch as u32)),
            ch => out.push(ch),
        }
    }
    out.push('"');
}

fn scoped_nodes(dom: &Dom, root: NodeId) -> Vec<NodeId> {
    if root >= dom.len() {
        return Vec::new();
    }
    let mut out = Vec::new();
    if dom.is_element(root) {
        out.push(root);
    }
    out.extend(dom.descendants(root));
    out
}

fn selector_nodes(dom: &Dom, root: NodeId, selector: &str) -> Vec<NodeId> {
    scoped_nodes(dom, root)
        .into_iter()
        .filter(|&node| dom.is_element(node) && dom.matches(node, selector))
        .collect()
}

fn class_nodes(dom: &Dom, root: NodeId, classes: &str) -> Vec<NodeId> {
    let wanted: Vec<&str> = classes.split_whitespace().collect();
    if wanted.is_empty() {
        return Vec::new();
    }
    scoped_nodes(dom, root)
        .into_iter()
        .filter(|&node| {
            let Some(attr) = dom.attr(node, "class") else {
                return false;
            };
            let present: Vec<&str> = attr.split_whitespace().collect();
            wanted.iter().all(|want| present.contains(want))
        })
        .collect()
}

fn title_node(dom: &Dom) -> Option<NodeId> {
    dom.descendants(crate::dom::DOCUMENT)
        .into_iter()
        .find(|&node| dom.tag(node) == Some("title"))
}

fn json_string_list(values: &[String]) -> String {
    let mut out = String::from("[");
    for (index, value) in values.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        push_json_string(&mut out, value);
    }
    out.push(']');
    out
}

fn class_tokens(dom: &Dom, node: NodeId) -> Vec<String> {
    dom.attr(node, "class")
        .map(|value| value.split_whitespace().map(str::to_string).collect())
        .unwrap_or_default()
}

fn set_class_tokens(dom: &mut Dom, node: NodeId, tokens: &[String]) -> Result<bool, JsError> {
    let before = dom.attr(node, "class").unwrap_or("").to_string();
    let after = tokens.join(" ");
    if before == after {
        return Ok(false);
    }
    if after.is_empty() {
        dom.remove_attribute(node, "class")
            .map_err(|error| JsError::new(error.to_string()))?;
    } else {
        dom.set_attribute(node, "class", &after)
            .map_err(|error| JsError::new(error.to_string()))?;
    }
    Ok(true)
}

macro_rules! dom_host {
    ($runtime:expr, $slot:expr, $name:literal, |$dom:ident, $args:ident| $body:expr) => {{
        let slot = $slot.clone();
        $runtime.define_host_function(
            $name,
            Box::new(move |args| {
                let $args = args;
                slot.with_dom(|$dom| $body)
            }),
        )?;
    }};
}

/// Install the DOM host functions + shim for one script turn. The returned
/// guard must outlive the script evaluation; dropping it unlinks the DOM.
pub(crate) fn install_dom_host_functions(
    dom: &mut Dom,
    url: &str,
    runtime: &mut dyn JsRuntime,
) -> Result<DomBindingGuard, JsError> {
    let slot = DomSlot::new(dom);
    let origin = crate::storage::parse_origin(url)
        .map(|origin| origin.as_string())
        .unwrap_or_default();
    let pathname = crate::storage::url_path(url);
    let mut location = String::from("{\"href\":");
    push_json_string(&mut location, url);
    location.push_str(",\"origin\":");
    push_json_string(&mut location, &origin);
    location.push_str(",\"pathname\":");
    push_json_string(&mut location, &pathname);
    location.push('}');

    dom_host!(runtime, slot, "__jawn_dom_document", |_dom, _args| {
        Ok(JsValue::Number(crate::dom::DOCUMENT as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_document_element", |dom, _args| {
        Ok(node_id_or_none(dom.document_element()))
    });
    dom_host!(runtime, slot, "__jawn_dom_head", |dom, _args| {
        Ok(node_id_or_none(dom.head()))
    });
    dom_host!(runtime, slot, "__jawn_dom_body", |dom, _args| {
        Ok(node_id_or_none(dom.body()))
    });
    dom_host!(runtime, slot, "__jawn_dom_title", |dom, _args| {
        let title = title_node(dom).map(|node| dom.text_content(node)).unwrap_or_default();
        Ok(JsValue::String(title))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_title", |dom, args| {
        let text = arg_str(args, 0, "document.title")?;
        if let Some(node) = title_node(dom) {
            dom.set_text_content(node, &text)
                .map_err(|error| JsError::new(error.to_string()))?;
            return Ok(JsValue::Undefined);
        }
        let title = dom.create_element("title");
        dom.set_text_content(title, &text)
            .map_err(|error| JsError::new(error.to_string()))?;
        let parent = dom.head().or_else(|| dom.document_element());
        if let Some(parent) = parent {
            dom.append_child(parent, title)
                .map_err(|error| JsError::new(error.to_string()))?;
        }
        Ok(JsValue::Undefined)
    });
    {
        let location_text = location.clone();
        runtime.define_host_function(
            "__jawn_dom_location",
            Box::new(move |_args| Ok(JsValue::String(location_text.clone()))),
        )?;
    }
    dom_host!(runtime, slot, "__jawn_dom_kind", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let kind = match dom.kind(node) {
            Some(NodeKind::Document) => "document",
            Some(NodeKind::Element(_)) => "element",
            Some(NodeKind::Text(_)) => "text",
            Some(NodeKind::Comment(_)) => "comment",
            None => "other",
        };
        Ok(JsValue::String(kind.to_string()))
    });
    dom_host!(runtime, slot, "__jawn_dom_tag", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(match dom.tag(node) {
            Some(tag) => JsValue::String(tag.to_string()),
            None => JsValue::Null,
        })
    });
    dom_host!(runtime, slot, "__jawn_dom_parent", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(node_id_or_none(dom.parent(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_child_count", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Number(dom.children(node).len() as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_child", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let index = arg_id(args, 1, "child index")?;
        Ok(node_id_or_none(dom.children(node).get(index).copied()))
    });
    dom_host!(runtime, slot, "__jawn_dom_children", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(ids_json(dom.children(node))))
    });
    dom_host!(runtime, slot, "__jawn_dom_element_children", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(ids_json(&dom.element_children(node))))
    });
    dom_host!(runtime, slot, "__jawn_dom_get_attr", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let name = arg_str(args, 1, "attribute name")?;
        Ok(match dom.attr(node, &name) {
            Some(value) => JsValue::String(value.to_string()),
            None => JsValue::Null,
        })
    });
    dom_host!(runtime, slot, "__jawn_dom_set_attr", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let name = arg_str(args, 1, "attribute name")?;
        let value = arg_str(args, 2, "attribute value")?;
        dom.set_attribute(node, &name, &value)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Undefined)
    });
    dom_host!(runtime, slot, "__jawn_dom_remove_attr", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let name = arg_str(args, 1, "attribute name")?;
        dom.remove_attribute(node, &name)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Undefined)
    });
    dom_host!(runtime, slot, "__jawn_dom_has_attr", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let name = arg_str(args, 1, "attribute name")?;
        Ok(JsValue::Bool(dom.has_attr(node, &name)))
    });
    dom_host!(runtime, slot, "__jawn_dom_text_content", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(dom.text_content(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_text_content", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let text = arg_str(args, 1, "text")?;
        dom.set_text_content(node, &text)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Undefined)
    });
    dom_host!(runtime, slot, "__jawn_dom_inner_html", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(dom.inner_html(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_inner_html", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let html = arg_str(args, 1, "HTML")?;
        dom.set_inner_html(node, &html)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Undefined)
    });
    dom_host!(runtime, slot, "__jawn_dom_outer_html", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(dom.outer_html(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_create_element", |dom, args| {
        let tag = arg_str(args, 0, "tag name")?;
        Ok(JsValue::Number(dom.create_element(&tag) as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_create_text", |dom, args| {
        let text = arg_str(args, 0, "text")?;
        Ok(JsValue::Number(dom.create_text(&text) as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_create_comment", |dom, args| {
        let text = arg_str(args, 0, "text")?;
        Ok(JsValue::Number(dom.create_comment(&text) as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_append_child", |dom, args| {
        let parent = arg_id(args, 0, "parent")?;
        let child = arg_id(args, 1, "child")?;
        dom.append_child(parent, child)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Number(child as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_insert_before", |dom, args| {
        let parent = arg_id(args, 0, "parent")?;
        let child = arg_id(args, 1, "child")?;
        let reference = arg_optional_id(args, 2, "reference")?;
        dom.insert_before(parent, child, reference)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Number(child as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_remove_child", |dom, args| {
        let parent = arg_id(args, 0, "parent")?;
        let child = arg_id(args, 1, "child")?;
        dom.remove_child(parent, child)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Number(child as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_remove", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        dom.remove_node(node)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Undefined)
    });
    dom_host!(runtime, slot, "__jawn_dom_matches", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let selector = arg_str(args, 1, "selector")?;
        Ok(JsValue::Bool(dom.matches(node, &selector)))
    });
    dom_host!(runtime, slot, "__jawn_dom_clone_node", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let deep = arg_bool(args, 1);
        let clone = dom
            .clone_node(node, deep)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Number(clone as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_get_element_by_id", |dom, args| {
        let root = arg_id(args, 0, "root")?;
        let wanted = arg_str(args, 1, "id")?;
        let found = scoped_nodes(dom, root)
            .into_iter()
            .find(|&node| dom.attr(node, "id") == Some(wanted.as_str()));
        Ok(node_id_or_none(found))
    });
    dom_host!(runtime, slot, "__jawn_dom_query_selector", |dom, args| {
        let root = arg_id(args, 0, "root")?;
        let selector = arg_str(args, 1, "selector")?;
        let found = selector_nodes(dom, root, &selector).into_iter().next();
        Ok(node_id_or_none(found))
    });
    dom_host!(runtime, slot, "__jawn_dom_query_selector_all", |dom, args| {
        let root = arg_id(args, 0, "root")?;
        let selector = arg_str(args, 1, "selector")?;
        let found = selector_nodes(dom, root, &selector);
        Ok(JsValue::String(ids_json(&found)))
    });
    dom_host!(runtime, slot, "__jawn_dom_elements_by_tag_name", |dom, args| {
        let root = arg_id(args, 0, "root")?;
        let tag = arg_str(args, 1, "tag name")?.to_ascii_lowercase();
        let found: Vec<NodeId> = scoped_nodes(dom, root)
            .into_iter()
            .filter(|&node| {
                dom.tag(node)
                    .map(|name| tag == "*" || name.eq_ignore_ascii_case(&tag))
                    .unwrap_or(false)
            })
            .collect();
        Ok(JsValue::String(ids_json(&found)))
    });
    dom_host!(runtime, slot, "__jawn_dom_elements_by_class_name", |dom, args| {
        let root = arg_id(args, 0, "root")?;
        let classes = arg_str(args, 1, "class names")?;
        let found = class_nodes(dom, root, &classes);
        Ok(JsValue::String(ids_json(&found)))
    });
    dom_host!(runtime, slot, "__jawn_dom_attr_names", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let names: Vec<String> = dom
            .attrs(node)
            .iter()
            .map(|(name, _)| name.clone())
            .collect();
        Ok(JsValue::String(json_string_list(&names)))
    });
    dom_host!(runtime, slot, "__jawn_dom_class_list", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(json_string_list(&class_tokens(dom, node))))
    });
    dom_host!(runtime, slot, "__jawn_dom_has_class", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let name = arg_str(args, 1, "class name")?;
        Ok(JsValue::Bool(class_tokens(dom, node).iter().any(|token| *token == name)))
    });
    dom_host!(runtime, slot, "__jawn_dom_add_class", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let name = arg_str(args, 1, "class name")?.trim().to_string();
        if name.is_empty() {
            return Ok(JsValue::Bool(false));
        }
        let mut tokens = class_tokens(dom, node);
        if tokens.iter().any(|token| *token == name) {
            return Ok(JsValue::Bool(false));
        }
        tokens.push(name);
        Ok(JsValue::Bool(set_class_tokens(dom, node, &tokens)?))
    });
    dom_host!(runtime, slot, "__jawn_dom_remove_class", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let name = arg_str(args, 1, "class name")?;
        let mut tokens = class_tokens(dom, node);
        let before = tokens.len();
        tokens.retain(|token| token != &name);
        if tokens.len() == before {
            return Ok(JsValue::Bool(false));
        }
        Ok(JsValue::Bool(set_class_tokens(dom, node, &tokens)?))
    });
    dom_host!(runtime, slot, "__jawn_dom_toggle_class", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let name = arg_str(args, 1, "class name")?.trim().to_string();
        if name.is_empty() {
            return Ok(JsValue::Bool(false));
        }
        let mut tokens = class_tokens(dom, node);
        let has = tokens.iter().any(|token| *token == name);
        let want = if args.len() > 2 { arg_bool(args, 2) } else { !has };
        if want == has {
            return Ok(JsValue::Bool(has));
        }
        if want {
            tokens.push(name);
        } else {
            tokens.retain(|token| *token != name);
        }
        set_class_tokens(dom, node, &tokens)?;
        Ok(JsValue::Bool(want))
    });
    dom_host!(runtime, slot, "__jawn_dom_closest", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let selector = arg_str(args, 1, "selector")?;
        let mut current = Some(node);
        while let Some(id) = current {
            if dom.is_element(id) && dom.matches(id, &selector) {
                return Ok(JsValue::Number(id as f64));
            }
            current = dom.parent(id);
        }
        Ok(JsValue::Number(-1.0))
    });
    dom_host!(runtime, slot, "__jawn_dom_value", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(dom.value(node).unwrap_or_default()))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_value", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let value = arg_str(args, 1, "value")?;
        Ok(JsValue::Bool(dom.set_value(node, value)))
    });
    dom_host!(runtime, slot, "__jawn_dom_checked", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.checked(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_checked", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.set_checked(node, arg_bool(args, 1))))
    });
    dom_host!(runtime, slot, "__jawn_dom_disabled", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.is_disabled(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_disabled", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let disabled = arg_bool(args, 1);
        let result = if disabled {
            dom.set_attribute(node, "disabled", "")
        } else {
            dom.remove_attribute(node, "disabled")
        };
        result.map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Undefined)
    });
    dom_host!(runtime, slot, "__jawn_dom_focus", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.focus(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_blur", |dom, _args| {
        Ok(JsValue::Bool(dom.blur()))
    });
    dom_host!(runtime, slot, "__jawn_dom_active_element", |dom, _args| {
        Ok(node_id_or_none(dom.active_element()))
    });
    dom_host!(runtime, slot, "__jawn_dom_form_owner", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(node_id_or_none(dom.form_owner(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_form_elements", |dom, args| {
        let form = arg_id(args, 0, "form")?;
        Ok(JsValue::String(ids_json(&dom.form_elements(form))))
    });

    runtime.eval(DOM_SHIM_JS)?;
    runtime.drain_jobs()?;
    Ok(DomBindingGuard { slot })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::routes::RouteKind;
    #[test]
    fn host_functions_read_and_mutate_the_live_dom() {
        let mut dom = Dom::parse("<div id=\"answer\" class=\"muted\">pending</div>");
        let mut runtime = RecordingRuntime::new();
        let guard = install_dom_host_functions(
            &mut dom,
            "https://jawnos.local/manager?x=1",
            &mut runtime,
        )
        .unwrap();
        assert!(runtime.evals[0].contains("globalThis.document = document"));
        let id = runtime
            .call_global(
                "__jawn_dom_get_element_by_id",
                &[0.into(), "answer".into()],
            )
            .unwrap();
        let id = id.as_f64().unwrap() as usize;
        runtime
            .call_global(
                "__jawn_dom_set_text_content",
                &[(id as f64).into(), "route ok".into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_dom_set_attr",
                &[(id as f64).into(), "data-state".into(), "ready".into()],
            )
            .unwrap();
        assert_eq!(dom.text_content(id), "route ok");
        assert_eq!(dom.attr(id, "data-state"), Some("ready"));
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_elements_by_class_name",
                    &[0.into(), "muted".into()],
                )
                .unwrap(),
            JsValue::String(format!("[{id}]"))
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_query_selector",
                    &[0.into(), ".muted".into()],
                )
                .unwrap(),
            JsValue::Number(id as f64)
        );
        assert_eq!(
            runtime.call_global("__jawn_dom_location", &[]).unwrap(),
            JsValue::String(
                "{\"href\":\"https://jawnos.local/manager?x=1\",\"origin\":\"https://jawnos.local\",\"pathname\":\"/manager\"}"
                    .into()
            )
        );
        drop(guard);
        let error = runtime
            .call_global(
                "__jawn_dom_get_element_by_id",
                &[0.0.into(), "answer".into()],
            )
            .unwrap_err();
        assert!(error.message.contains("scope ended"), "{}", error.message);
    }

    #[test]
    fn form_state_and_focus_host_functions_update_the_dom() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input id=\"a\" name=\"q\" value=\"start\">\
             <input id=\"c\" type=\"checkbox\"><textarea id=\"t\">hi</textarea>\
             <select id=\"s\"><option value=\"one\">1</option>\
             <option value=\"two\">2</option></select>\
             <button id=\"b\">Go</button></form>",
        );
        let mut runtime = RecordingRuntime::new();
        let guard =
            install_dom_host_functions(&mut dom, "https://example.test/form", &mut runtime).unwrap();
        assert!(runtime.evals[0].contains("__jawn_dom_set_value"));
        assert!(runtime.evals[0].contains("get activeElement")
            || runtime.evals[0].contains("document, 'activeElement'"));
        let a = dom.get_element_by_id("a").unwrap();
        let c = dom.get_element_by_id("c").unwrap();
        let f = dom.get_element_by_id("f").unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_dom_set_value", &[(a as f64).into(), "typed".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.value(a).as_deref(), Some("typed"));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_value", &[(a as f64).into()])
                .unwrap(),
            JsValue::String("typed".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_set_checked", &[(c as f64).into(), true.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(dom.checked(c));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_focus", &[(a as f64).into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.active_element(), Some(a));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_active_element", &[])
                .unwrap(),
            JsValue::Number(a as f64)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_form_owner", &[(a as f64).into()])
                .unwrap(),
            JsValue::Number(f as f64)
        );
        let form_elements = dom.form_elements(f);
        assert!(form_elements.contains(&a) && form_elements.contains(&c));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_form_elements", &[(f as f64).into()])
                .unwrap(),
            JsValue::String(ids_json(&form_elements))
        );
        runtime
            .call_global("__jawn_dom_set_disabled", &[(a as f64).into(), true.into()])
            .unwrap();
        assert!(dom.is_disabled(a));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_disabled", &[(a as f64).into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        runtime
            .call_global("__jawn_dom_set_disabled", &[(a as f64).into(), false.into()])
            .unwrap();
        assert!(!dom.is_disabled(a));
        assert_eq!(
            runtime.call_global("__jawn_dom_blur", &[]).unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.active_element(), None);
        drop(guard);
    }

    #[test]
    fn class_list_attr_names_and_closest_host_functions_drive_the_dom() {
        let mut dom = Dom::parse(
            "<div id=\"outer\" class=\"a b\" data-role=\"card\">\
             <span id=\"inner\" class=\"a\">x</span></div>",
        );
        let mut runtime = RecordingRuntime::new();
        let guard = install_dom_host_functions(&mut dom, "https://example.test/", &mut runtime)
            .unwrap();
        assert!(runtime.evals[0].contains("__jawn_dom_closest"));
        assert!(runtime.evals[0].contains("classList"));
        assert!(runtime.evals[0].contains("dataset"));
        assert!(runtime.evals[0].contains("setProperty"));
        let outer = dom.get_element_by_id("outer").unwrap();
        let inner = dom.get_element_by_id("inner").unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_dom_class_list", &[(outer as f64).into()])
                .unwrap(),
            JsValue::String("[\"a\",\"b\"]".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_has_class", &[(outer as f64).into(), "b".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_remove_class", &[(outer as f64).into(), "a".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.attr(outer, "class"), Some("b"));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_add_class", &[(outer as f64).into(), "c".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.attr(outer, "class"), Some("b c"));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_toggle_class", &[(outer as f64).into(), "c".into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(dom.attr(outer, "class"), Some("b"));
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_toggle_class",
                    &[(outer as f64).into(), "c".into(), true.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.attr(outer, "class"), Some("b c"));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_remove_class", &[(inner as f64).into(), "a".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.attr(inner, "class"), None);
        assert_eq!(
            runtime
                .call_global("__jawn_dom_attr_names", &[(outer as f64).into()])
                .unwrap(),
            JsValue::String("[\"id\",\"class\",\"data-role\"]".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_closest", &[(inner as f64).into(), ".c".into()])
                .unwrap()
                .as_f64(),
            Some(outer as f64)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_closest", &[(inner as f64).into(), "span".into()])
                .unwrap()
                .as_f64(),
            Some(inner as f64)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_closest", &[(inner as f64).into(), "table".into()])
                .unwrap()
                .as_f64(),
            Some(-1.0)
        );
        drop(guard);
    }

    #[cfg(feature = "spidermonkey")]
    #[test]
    fn spider_monkey_renders_route_data_into_the_page() {
        use crate::route_bridge::{RouteCall, RouteTransport};
        use crate::Page;

        struct ClockRoute;
        impl RouteTransport for ClockRoute {
            fn call(&mut self, call: &RouteCall) -> Result<String, JsError> {
                assert_eq!(call.name(), "clock.timers");
                assert_eq!(call.spec.kind, RouteKind::Read);
                Ok("{\"path\":\"/manager/clock/state\",\"alarms\":[],\"timers\":[]}".to_string())
            }
        }

        let mut page = Page::parse(
            "<title>Routes</title>\
             <div id=\"answer\" class=\"muted\">pending</div>\
             <script>\
               var answer = jawnos.route('clock.timers');\
               var el = document.getElementById('answer');\
               el.textContent = 'route ' + answer.path;\
               el.setAttribute('data-state', 'ready');\
               var hits = 0;\
               el.addEventListener('ping', function (event) {\
                 hits += 1;\
                 event.target.setAttribute('data-hit', String(hits));\
               });\
               el.dispatchEvent(new Event('ping', { bubbles: true }));\
               document.title = 'Loaded';\
               globalThis.titleValue = document.title;\
               globalThis.sameNode =\
                 document.querySelector('.muted') === document.getElementById('answer');\
             </script>",
        );
        let mut runtime = crate::SpiderMonkeyRuntime::with_route_bridge(ClockRoute)
            .expect("SpiderMonkey runtime");
        page.run_scripts_for_url_with_dom("https://jawnos.local/manager", &mut runtime)
            .unwrap();
        let id = page.dom.get_element_by_id("answer").unwrap();
        assert_eq!(page.dom.text_content(id), "route /manager/clock/state");
        assert_eq!(page.dom.attr(id, "data-state"), Some("ready"));
        assert_eq!(page.dom.attr(id, "data-hit"), Some("1"));
        let title = page.dom.elements_by_tag_name("title")[0];
        assert_eq!(page.dom.text_content(title), "Loaded");
        assert_eq!(
            runtime.eval("titleValue").unwrap(),
            JsValue::String("Loaded".into())
        );
        assert_eq!(
            runtime.eval("sameNode").unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime.eval("window.location.pathname").unwrap(),
            JsValue::String("/manager".into())
        );
    }
}
