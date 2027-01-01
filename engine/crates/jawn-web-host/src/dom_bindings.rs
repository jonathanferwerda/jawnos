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

use crate::console_log::{ConsoleLevel, ConsoleLog};
use crate::dom::{compile_selector, Dom, NodeId, NodeKind};
use crate::events::{Event, Modifiers};
use crate::layout_api::LayoutBindings;
use crate::policy::JQueryPolicy;
use crate::runtime::{JsError, JsRuntime, JsValue};
use crate::Page;

/// Largest string a single DOM host call accepts (A4.5).
const MAX_BINDING_STRING_BYTES: usize = 8 * 1024 * 1024;

/// JavaScript that installs `document`, node/element wrappers, `window` and
/// `Event`/`CustomEvent` over the `__jawn_dom_*` host functions.
pub const DOM_SHIM_JS: &str = r#"
(function () {
  var DOCUMENT = __jawn_dom_document();
  var wrappers = Object.create(null);
  var listeners = Object.create(null);
  // Per-node DOM helper objects (style/classList/dataset) are cached so every
  // property read returns the same object instead of allocating fresh closures
  // per access (job 00001049 transient heap peak on the live Manager/Music).
  var classLists = Object.create(null);
  var styles = Object.create(null);
  var datasets = Object.create(null);
  // DOM node wrappers and their listener lists are cached by node id so a node
  // keeps one identity. A removed/replaced subtree must drop its cached entries
  // or a long-lived page (the Manager desktop with the p2p panel) keeps every
  // node it ever built reachable from here until the heap cap stalls the host
  // (job 00000740).
  function forgetSubtree(rootId) {
    if (rootId === null || rootId === undefined || rootId === '') return;
    var stack = [Number(rootId)];
    var removed = Object.create(null);
    while (stack.length) {
      var n = stack.pop();
      if (!isFinite(n) || n < 0) continue;
      n = Math.floor(n);
      if (removed[n]) continue;
      removed[n] = true;
      delete wrappers[n];
      delete classLists[n];
      delete styles[n];
      delete datasets[n];
      if (typeof globalThis !== 'undefined' && typeof globalThis.__jawn_dom_forget_node === 'function') {
        try { globalThis.__jawn_dom_forget_node(n); } catch (e) {}
      }
      var kids = [];
      try { kids = JSON.parse(String(__jawn_dom_children(n))); } catch (e) { kids = []; }
      for (var i = 0; i < kids.length; i++) stack.push(kids[i]);
    }
    for (var key in listeners) {
      var cut = key.indexOf(':');
      if (cut > 0 && removed[Number(key.slice(0, cut))]) delete listeners[key];
    }
  }
  function forgetChildren(id) {
    var kids = [];
    try { kids = JSON.parse(String(__jawn_dom_children(id))); } catch (e) { kids = []; }
    for (var i = 0; i < kids.length; i++) forgetSubtree(kids[i]);
  }
  // DOM nodes are host objects, not plain objects: real nodes sit on a Node
  // prototype whose constructor is not Object, so jQuery's isPlainObject(node)
  // is false and a deep jQuery.extend does not walk parentNode cycles
  // (jQuery UI's feature tests extend nodes; job 00000483).
  var nodeProto = {
    constructor: function Node() {},
    get nodeType() { var id = this._id;
      if (this._fragment) return 11;
      var kind = kindOf(id);
      if (kind === 'element') return 1;
      if (kind === 'text') return 3;
      if (kind === 'comment') return 8;
      if (kind === 'document') return 9;
      return 0;
    },
    get tagName() { var id = this._id;
      var tag = __jawn_dom_tag(id);
      return tag === null || tag === undefined ? '' : String(tag).toUpperCase();
    },
    get nodeName() { var id = this._id;
      var kind = kindOf(id);
      if (kind === 'element') return this.tagName;
      if (kind === 'text') return '#text';
      if (kind === 'comment') return '#comment';
      if (kind === 'document') return '#document';
      return '';
    },
    DOCUMENT_POSITION_DISCONNECTED: 1,
    DOCUMENT_POSITION_PRECEDING: 2,
    DOCUMENT_POSITION_FOLLOWING: 4,
    DOCUMENT_POSITION_CONTAINS: 8,
    DOCUMENT_POSITION_CONTAINED_BY: 16,
    get id() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'id');
      return value === null || value === undefined ? '' : String(value);
    },
    set id(value) { var id = this._id; __jawn_dom_set_attr(id, 'id', String(value)); },
    get className() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'class');
      return value === null || value === undefined ? '' : String(value);
    },
    set className(value) { var id = this._id; helperInvalidate(id, 'class'); __jawn_dom_set_attr(id, 'class', String(value)); },
    get classList() { var id = this._id;
      var cached = classLists[id];
      if (!cached) { cached = classListFor(id); classLists[id] = cached; }
      return cached;
    },
    get dataset() { var id = this._id;
      var cached = datasets[id];
      if (!cached) { cached = datasetFor(id); datasets[id] = cached; }
      return cached;
    },
    get style() { var id = this._id;
      var cached = styles[id];
      if (!cached) { cached = styleFor(id); styles[id] = cached; }
      return cached;
    },
    get nodeValue() { var id = this._id;
      var value = __jawn_dom_node_value(id);
      return value === null || value === undefined ? null : String(value);
    },
    set nodeValue(value) { var id = this._id; __jawn_dom_set_node_value(id, value === null ? '' : String(value)); },
    get textContent() { var id = this._id; return String(__jawn_dom_text_content(id)); },
    set textContent(value) { var id = this._id; forgetChildren(id); __jawn_dom_set_text_content(id, String(value)); },
    get text() { var id = this._id; return String(__jawn_dom_text_content(id)); },
    set text(value) { var id = this._id; __jawn_dom_set_text_content(id, String(value)); },
    get src() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'src');
      return value === null || value === undefined ? '' : String(value);
    },
    set src(value) { var id = this._id; __jawn_dom_set_attr(id, 'src', String(value)); },
    get width() { var id = this._id; return imageDimension(id, 'width'); },
    set width(value) { var id = this._id; __jawn_dom_set_attr(id, 'width', String(value)); },
    get height() { var id = this._id; return imageDimension(id, 'height'); },
    set height(value) { var id = this._id; __jawn_dom_set_attr(id, 'height', String(value)); },
    get naturalWidth() { var id = this._id; return Number(imageInfo(id).width) || 0; },
    get naturalHeight() { var id = this._id; return Number(imageInfo(id).height) || 0; },
    get complete() { var id = this._id; return !!imageInfo(id).complete; },
    get href() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'href');
      return value === null || value === undefined ? '' : String(value);
    },
    set href(value) { var id = this._id; __jawn_dom_set_attr(id, 'href', String(value)); },
    get rel() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'rel');
      return value === null || value === undefined ? '' : String(value);
    },
    set rel(value) { var id = this._id; __jawn_dom_set_attr(id, 'rel', String(value)); },
    get media() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'media');
      return value === null || value === undefined ? '' : String(value);
    },
    set media(value) { var id = this._id; __jawn_dom_set_attr(id, 'media', String(value)); },
    get async() { var id = this._id; return !!__jawn_dom_has_attr(id, 'async'); },
    set async(value) { var id = this._id;
      if (value) __jawn_dom_set_attr(id, 'async', '');
      else __jawn_dom_remove_attr(id, 'async');
    },
    get defer() { var id = this._id; return !!__jawn_dom_has_attr(id, 'defer'); },
    set defer(value) { var id = this._id;
      if (value) __jawn_dom_set_attr(id, 'defer', '');
      else __jawn_dom_remove_attr(id, 'defer');
    },
    get onload() { var id = this._id; return handlerFor(id, 'load'); },
    set onload(fn) { var id = this._id; setHandler(id, 'load', fn); },
    get onerror() { var id = this._id; return handlerFor(id, 'error'); },
    set onerror(fn) { var id = this._id; setHandler(id, 'error', fn); },
    get innerHTML() { var id = this._id; return String(__jawn_dom_inner_html(id)); },
    set innerHTML(value) { var id = this._id; forgetChildren(id); __jawn_dom_set_inner_html(id, String(value)); },
    get outerHTML() { var id = this._id; return String(__jawn_dom_outer_html(id)); },
    getBoundingClientRect: function () { var id = this._id;
      return JSON.parse(String(__jawn_dom_bounding_rect(id)));
    },
    getClientRects: function () { var id = this._id;
      var rect = this.getBoundingClientRect();
      return (rect.width || rect.height) ? [rect] : [];
    },
    animate: function (keyframes, options) { var id = this._id; return waapiAnimate(id, keyframes, options); },
    get clientWidth() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_client_metrics(id))).width);
    },
    get clientHeight() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_client_metrics(id))).height);
    },
    get offsetWidth() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_bounding_rect(id))).width);
    },
    get offsetHeight() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_bounding_rect(id))).height);
    },
    get offsetLeft() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_bounding_rect(id))).left) || 0;
    },
    get offsetTop() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_bounding_rect(id))).top) || 0;
    },
    get scrollLeft() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_scroll(id))).left);
    },
    set scrollLeft(value) { var id = this._id;
      __jawn_dom_set_scroll(id, Number(value), this.scrollTop);
    },
    get scrollTop() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_scroll(id))).top);
    },
    set scrollTop(value) { var id = this._id;
      __jawn_dom_set_scroll(id, this.scrollLeft, Number(value));
    },
    get scrollWidth() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_scroll_metrics(id))).width);
    },
    get scrollHeight() { var id = this._id;
      return Number(JSON.parse(String(__jawn_dom_scroll_metrics(id))).height);
    },
    scrollTo: function (left, top) { var id = this._id;
      if (left && typeof left === 'object') {
        top = left.top;
        left = left.left;
      }
      __jawn_dom_set_scroll(id, Number(left) || 0, Number(top) || 0);
    },
    scrollBy: function (dx, dy) { var id = this._id;
      if (dx && typeof dx === 'object') {
        dy = dx.top;
        dx = dx.left;
      }
      __jawn_dom_set_scroll(
        id, this.scrollLeft + (Number(dx) || 0), this.scrollTop + (Number(dy) || 0));
    },
    get parentNode() { var id = this._id; return wrap(__jawn_dom_parent(id)); },
    get ownerDocument() { var id = this._id;
      return kindOf(id) === 'document' ? null : wrap(DOCUMENT);
    },
    get localName() { var id = this._id;
      var tag = __jawn_dom_tag(id);
      return tag === null || tag === undefined ? '' : String(tag).toLowerCase();
    },
    get isConnected() { var id = this._id;
      var root = Number(__jawn_dom_get_root_node(id));
      return isFinite(root) && root === DOCUMENT;
    },
    get parentElement() { var id = this._id;
      var parent = Number(__jawn_dom_parent(id));
      if (!isFinite(parent) || parent < 0 || kindOf(parent) !== 'element') return null;
      return wrap(parent);
    },
    get children() { var id = this._id;
      return JSON.parse(String(__jawn_dom_element_children(id))).map(wrap);
    },
    get childNodes() { var id = this._id;
      return JSON.parse(String(__jawn_dom_children(id))).map(wrap);
    },
    get firstChild() { var id = this._id;
      var count = Number(__jawn_dom_child_count(id));
      return count > 0 ? wrap(__jawn_dom_child(id, 0)) : null;
    },
    get lastChild() { var id = this._id;
      var count = Number(__jawn_dom_child_count(id));
      return count > 0 ? wrap(__jawn_dom_child(id, count - 1)) : null;
    },
    get nextSibling() { var id = this._id;
      var parent = Number(__jawn_dom_parent(id));
      if (!isFinite(parent) || parent < 0) return null;
      var all = JSON.parse(String(__jawn_dom_children(parent)));
      for (var i = 0; i < all.length - 1; i++) {
        if (Number(all[i]) === id) return wrap(all[i + 1]);
      }
      return null;
    },
    get previousSibling() { var id = this._id;
      var parent = Number(__jawn_dom_parent(id));
      if (!isFinite(parent) || parent < 0) return null;
      var all = JSON.parse(String(__jawn_dom_children(parent)));
      for (var i = 1; i < all.length; i++) {
        if (Number(all[i]) === id) return wrap(all[i - 1]);
      }
      return null;
    },
    get firstElementChild() { var id = this._id;
      var list = JSON.parse(String(__jawn_dom_element_children(id)));
      return list.length ? wrap(list[0]) : null;
    },
    get lastElementChild() { var id = this._id;
      var list = JSON.parse(String(__jawn_dom_element_children(id)));
      return list.length ? wrap(list[list.length - 1]) : null;
    },
    get childElementCount() { var id = this._id;
      return JSON.parse(String(__jawn_dom_element_children(id))).length;
    },
    get nextElementSibling() { var id = this._id;
      var parent = Number(__jawn_dom_parent(id));
      if (!isFinite(parent) || parent < 0) return null;
      var all = JSON.parse(String(__jawn_dom_element_children(parent)));
      for (var i = 0; i < all.length - 1; i++) {
        if (Number(all[i]) === id) return wrap(all[i + 1]);
      }
      return null;
    },
    get previousElementSibling() { var id = this._id;
      var parent = Number(__jawn_dom_parent(id));
      if (!isFinite(parent) || parent < 0) return null;
      var all = JSON.parse(String(__jawn_dom_element_children(parent)));
      for (var i = 1; i < all.length; i++) {
        if (Number(all[i]) === id) return wrap(all[i - 1]);
      }
      return null;
    },
    hasChildNodes: function () { var id = this._id; return Number(__jawn_dom_child_count(id)) > 0; },
    getAttribute: function (name) { var id = this._id;
      var value = __jawn_dom_get_attr(id, String(name));
      return value === null || value === undefined ? null : String(value);
    },
    getAttributeNS: function (namespace, name) { var id = this._id;
      var key = String(name === undefined || name === null ? '' : name);
      var value = __jawn_dom_get_attr(id, key);
      if (value === null || value === undefined) {
        value = __jawn_dom_get_attr(id, 'xlink:' + key);
      }
      if (value === null || value === undefined) {
        value = __jawn_dom_get_attr(id, 'xml:' + key);
      }
      return value === null || value === undefined ? null : String(value);
    },
    setAttribute: function (name, value) { var id = this._id;
      helperInvalidate(id, name);
      __jawn_dom_set_attr(id, String(name), String(value));
    },
    removeAttribute: function (name) { var id = this._id;
      helperInvalidate(id, name);
      __jawn_dom_remove_attr(id, String(name));
    },
    getRootNode: function () { var id = this._id; return wrap(__jawn_dom_get_root_node(id)); },
    contains: function (other) { var id = this._id;
      return !!(other && other._id !== undefined && __jawn_dom_contains(id, Number(other._id)));
    },
    isEqualNode: function (other) { var id = this._id;
      return !!(other && other._id !== undefined && __jawn_dom_is_equal_node(id, Number(other._id)));
    },
    compareDocumentPosition: function (other) { var id = this._id;
      return other && other._id !== undefined
        ? Number(__jawn_dom_compare_document_position(id, Number(other._id))) : 1;
    },
    normalize: function () { var id = this._id; __jawn_dom_normalize(id); },
    hasAttribute: function (name) { var id = this._id; return !!__jawn_dom_has_attr(id, String(name)); },
    appendChild: function (child) { var id = this._id;
      if (child && child._fragment) {
        var kids = JSON.parse(String(__jawn_dom_children(child._id))).map(wrap);
        for (var i = 0; i < kids.length; i++) __jawn_dom_append_child(id, kids[i]._id);
        return child;
      }
      __jawn_dom_append_child(id, child._id);
      return child;
    },
    insertBefore: function (child, reference) { var id = this._id;
      if (child && child._fragment) {
        var kids = JSON.parse(String(__jawn_dom_children(child._id))).map(wrap);
        var ref = reference ? reference._id : -1;
        for (var i = 0; i < kids.length; i++) __jawn_dom_insert_before(id, kids[i]._id, ref);
        return child;
      }
      __jawn_dom_insert_before(id, child._id, reference ? reference._id : -1);
      return child;
    },
    removeChild: function (child) { var id = this._id; __jawn_dom_remove_child(id, child._id); return child; },
    replaceChild: function (child, oldChild) { var id = this._id;
      var oldId = oldChild && oldChild._id !== undefined ? Number(oldChild._id) : -1;
      if (oldId >= 0 && Number(__jawn_dom_parent(oldId)) === id) {
        var nodes = expandNodes([child]);
        for (var i = 0; i < nodes.length; i++) {
          var nodeId = nodes[i] && nodes[i]._id !== undefined
            ? nodes[i]._id : __jawn_dom_create_text(String(nodes[i]));
          __jawn_dom_insert_before(id, nodeId, oldId);
        }
        forgetSubtree(oldId);
        __jawn_dom_remove_child(id, oldId);
      }
      return oldChild;
    },
    remove: function () { var id = this._id; forgetSubtree(id); __jawn_dom_remove(id); },
    prepend: function () { var id = this._id;
      var first = Number(__jawn_dom_child(id, 0));
      var ref = first >= 0 ? first : -1;
      var nodes = expandNodes(arguments);
      for (var i = 0; i < nodes.length; i++) {
        var nodeId = nodes[i] && nodes[i]._id !== undefined
          ? nodes[i]._id : __jawn_dom_create_text(String(nodes[i]));
        __jawn_dom_insert_before(id, nodeId, ref);
      }
    },
    append: function () { var id = this._id;
      var nodes = expandNodes(arguments);
      for (var i = 0; i < nodes.length; i++) {
        var nodeId = nodes[i] && nodes[i]._id !== undefined
          ? nodes[i]._id : __jawn_dom_create_text(String(nodes[i]));
        __jawn_dom_append_child(id, nodeId);
      }
    },
    replaceChildren: function () { var id = this._id;
      forgetChildren(id);
      var kids = JSON.parse(String(__jawn_dom_children(id)));
      for (var i = 0; i < kids.length; i++) __jawn_dom_remove_child(id, kids[i]);
      this.append.apply(this, arguments);
    },
    before: function () { var id = this._id;
      var parent = Number(__jawn_dom_parent(id));
      if (!isFinite(parent) || parent < 0) return;
      var nodes = expandNodes(arguments);
      for (var i = 0; i < nodes.length; i++) {
        var nodeId = nodes[i] && nodes[i]._id !== undefined
          ? nodes[i]._id : __jawn_dom_create_text(String(nodes[i]));
        __jawn_dom_insert_before(parent, nodeId, id);
      }
    },
    after: function () { var id = this._id;
      var parent = Number(__jawn_dom_parent(id));
      if (!isFinite(parent) || parent < 0) return;
      var next = Number(__jawn_dom_next_sibling(id));
      var ref = next >= 0 ? next : -1;
      var nodes = expandNodes(arguments);
      for (var i = 0; i < nodes.length; i++) {
        var nodeId = nodes[i] && nodes[i]._id !== undefined
          ? nodes[i]._id : __jawn_dom_create_text(String(nodes[i]));
        __jawn_dom_insert_before(parent, nodeId, ref);
      }
    },
    replaceWith: function () { var id = this._id;
      var parent = Number(__jawn_dom_parent(id));
      if (!isFinite(parent) || parent < 0) return;
      var next = Number(__jawn_dom_next_sibling(id));
      var ref = next >= 0 ? next : -1;
      var nodes = expandNodes(arguments);
      for (var i = 0; i < nodes.length; i++) {
        var nodeId = nodes[i] && nodes[i]._id !== undefined
          ? nodes[i]._id : __jawn_dom_create_text(String(nodes[i]));
        __jawn_dom_insert_before(parent, nodeId, ref);
      }
      forgetSubtree(id);
      __jawn_dom_remove_child(parent, id);
    },
    insertAdjacentHTML: function (position, html) { var id = this._id;
      __jawn_dom_insert_adjacent_html(id, String(position), String(html));
    },
    insertAdjacentText: function (position, text) { var id = this._id;
      this.insertAdjacentElement(position,
        wrap(__jawn_dom_create_text(String(text))));
    },
    insertAdjacentElement: function (position, element) { var id = this._id;
      if (!element || element._id === undefined) return null;
      var where = String(position).toLowerCase();
      if (where === 'afterbegin') {
        var first = Number(__jawn_dom_child(id, 0));
        __jawn_dom_insert_before(id, element._id, first >= 0 ? first : -1);
      } else if (where === 'beforeend') {
        __jawn_dom_append_child(id, element._id);
      } else if (where === 'beforebegin' || where === 'afterend') {
        var parent = Number(__jawn_dom_parent(id));
        if (parent < 0) return null;
        var ref = where === 'beforebegin'
          ? Number(id) : Number(__jawn_dom_next_sibling(id));
        __jawn_dom_insert_before(parent, element._id, ref >= 0 ? ref : -1);
      } else {
        return null;
      }
      return element;
    },
    cloneNode: function (deep) { var id = this._id; return wrap(__jawn_dom_clone_node(id, !!deep)); },
    matches: function (selector) { var id = this._id; return !!__jawn_dom_matches(id, String(selector)); },
    closest: function (selector) { var id = this._id;
      return wrap(__jawn_dom_closest(id, String(selector)));
    },
    querySelector: function (selector) { var id = this._id;
      return wrap(__jawn_dom_query_selector(id, String(selector)));
    },
    querySelectorAll: function (selector) { var id = this._id;
      return JSON.parse(String(__jawn_dom_query_selector_all(id, String(selector)))).map(wrap);
    },
    getElementsByTagName: function (tag) { var id = this._id;
      return JSON.parse(String(__jawn_dom_elements_by_tag_name(id, String(tag)))).map(wrap);
    },
    getElementsByClassName: function (classes) { var id = this._id;
      return JSON.parse(String(__jawn_dom_elements_by_class_name(id, String(classes)))).map(wrap);
    },
    getElementById: function (wanted) { var id = this._id;
      return wrap(__jawn_dom_get_element_by_id(id, String(wanted)));
    },
    addEventListener: function (type, listener, options) { var id = this._id;
      if (typeof listener !== 'function') return;
      var capture = typeof options === 'boolean' ? options : !!(options && options.capture);
      var once = !!(options && options.once);
      var key = id + ':' + String(type).toLowerCase();
      var list = listeners[key] || (listeners[key] = []);
      list.push({ fn: listener, capture: capture, once: once });
    },
    removeEventListener: function (type, listener, options) { var id = this._id;
      var capture = typeof options === 'boolean' ? options : !!(options && options.capture);
      var key = id + ':' + String(type).toLowerCase();
      var list = listeners[key];
      if (!list) return;
      listeners[key] = list.filter(function (entry) {
        return entry.fn !== listener || entry.capture !== capture;
      });
    },
    dispatchEvent: function (event) { var id = this._id; return dispatch(id, event); },
    click: function () { var id = this._id;
      return this.dispatchEvent(new Event('click', { bubbles: true, cancelable: true }));
    },
    get name() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'name');
      return value === null || value === undefined ? '' : String(value);
    },
    set name(value) { var id = this._id; __jawn_dom_set_attr(id, 'name', String(value)); },
    get type() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'type');
      if (value !== null && value !== undefined) return String(value);
      return this.tagName === 'INPUT' ? 'text' : '';
    },
    set type(value) { var id = this._id; __jawn_dom_set_attr(id, 'type', String(value)); },
    get readOnly() { var id = this._id; return !!__jawn_dom_has_attr(id, 'readonly'); },
    set readOnly(value) { var id = this._id;
      if (value) __jawn_dom_set_attr(id, 'readonly', '');
      else __jawn_dom_remove_attr(id, 'readonly');
    },
    get required() { var id = this._id; return !!__jawn_dom_has_attr(id, 'required'); },
    set required(value) { var id = this._id;
      if (value) __jawn_dom_set_attr(id, 'required', '');
      else __jawn_dom_remove_attr(id, 'required');
    },
    get placeholder() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'placeholder');
      return value === null || value === undefined ? '' : String(value);
    },
    set placeholder(value) { var id = this._id; __jawn_dom_set_attr(id, 'placeholder', String(value)); },
    get defaultValue() { var id = this._id; return String(__jawn_dom_default_value(id)); },
    set defaultValue(value) { var id = this._id;
      if (this.tagName === 'TEXTAREA') __jawn_dom_set_text_content(id, String(value));
      else __jawn_dom_set_attr(id, 'value', String(value));
    },
    get defaultChecked() { var id = this._id; return !!__jawn_dom_default_checked(id); },
    set defaultChecked(value) { var id = this._id;
      if (value) __jawn_dom_set_attr(id, 'checked', '');
      else __jawn_dom_remove_attr(id, 'checked');
    },
    get labels() { var id = this._id; return JSON.parse(String(__jawn_dom_labels(id))).map(wrap); },
    stepUp: function (steps) { var id = this._id;
      var n = steps === undefined ? 1 : Number(steps);
      return !!__jawn_dom_step_up(id, isFinite(n) ? n : 1);
    },
    stepDown: function (steps) { var id = this._id;
      var n = steps === undefined ? 1 : Number(steps);
      return !!__jawn_dom_step_down(id, isFinite(n) ? n : 1);
    },
    get value() { var id = this._id; return String(__jawn_dom_value(id)); },
    set value(value) { var id = this._id; __jawn_dom_set_value(id, String(value)); },
    get checked() { var id = this._id; return !!__jawn_dom_checked(id); },
    set checked(value) { var id = this._id; __jawn_dom_set_checked(id, !!value); },
    get disabled() { var id = this._id; return !!__jawn_dom_disabled(id); },
    set disabled(value) { var id = this._id; __jawn_dom_set_disabled(id, !!value); },
    get form() { var id = this._id; return wrap(__jawn_dom_form_owner(id)); },
    get elements() { var id = this._id;
      if (this.tagName !== 'FORM') return [];
      return JSON.parse(String(__jawn_dom_form_elements(id))).map(wrap);
    },
    focus: function () { var id = this._id;
      if (__jawn_dom_focus(id)) this.dispatchEvent(new Event('focus'));
    },
    blur: function () { var id = this._id;
      if (__jawn_dom_blur(id)) this.dispatchEvent(new Event('blur'));
    },
    get options() { var id = this._id;
      if (this.tagName !== 'SELECT') return [];
      return this.children.filter(function (child) { return child.tagName === 'OPTION'; });
    },
    get multiple() { var id = this._id; return !!__jawn_dom_has_attr(id, 'multiple'); },
    get selectedIndex() { var id = this._id;
      if (this.tagName !== 'SELECT') return -1;
      var values = JSON.parse(String(__jawn_dom_selected_values(id)));
      if (!values.length) return -1;
      var opts = this.options;
      for (var i = 0; i < opts.length; i++) {
        if (opts[i].value === values[0]) return i;
      }
      return -1;
    },
    set selectedIndex(index) { var id = this._id;
      var opts = this.options;
      var i = Number(index);
      if (isFinite(i) && i >= 0 && i < opts.length) {
        __jawn_dom_set_selected_values(id, opts[i].value);
      } else {
        __jawn_dom_set_selected_values(id);
      }
    },
    get selectedValues() { var id = this._id;
      return JSON.parse(String(__jawn_dom_selected_values(id)));
    },
    set selectedValues(values) { var id = this._id;
      var list = values || [];
      var callArgs = [id];
      for (var i = 0; i < list.length; i++) callArgs.push(String(list[i]));
      Function.prototype.apply.call(__jawn_dom_set_selected_values, null, callArgs);
    },
    get files() { var id = this._id; return JSON.parse(String(__jawn_dom_files(id))); },
    set files(names) { var id = this._id;
      var list = names || [];
      var callArgs = [id];
      for (var i = 0; i < list.length; i++) callArgs.push(String(list[i]));
      Function.prototype.apply.call(__jawn_dom_set_files, null, callArgs);
    },
    get validity() { var id = this._id;
      var raw = __jawn_dom_validity_json(id);
      if (raw === null || raw === undefined) return { valid: true };
      return JSON.parse(String(raw));
    },
    get validationMessage() { var id = this._id; return String(__jawn_dom_validation_message(id)); },
    checkValidity: function () { var id = this._id; return !!__jawn_dom_check_validity(id); },
    reportValidity: function () { var id = this._id; return !!__jawn_dom_report_validity(id); },
    setCustomValidity: function (message) { var id = this._id; return !!__jawn_dom_set_custom_validity(id, String(message)); },
    submit: function () { var id = this._id; return !!__jawn_dom_form_submit(id); },
    requestSubmit: function (submitter) { var id = this._id;
      var which = submitter && submitter._id !== undefined ? Number(submitter._id) : -1;
      return !!__jawn_dom_form_request_submit(id, which);
    },
    reset: function () { var id = this._id; return !!__jawn_dom_form_reset(id); },
    get action() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'action');
      return value === null || value === undefined ? '' : String(value);
    },
    set action(value) { var id = this._id; __jawn_dom_set_attr(id, 'action', String(value)); },
    get method() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'method');
      return value === null || value === undefined || String(value) === '' ? 'get' : String(value).toLowerCase();
    },
    set method(value) { var id = this._id; __jawn_dom_set_attr(id, 'method', String(value)); },
    get enctype() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'enctype');
      return value === null || value === undefined || String(value) === ''
        ? 'application/x-www-form-urlencoded' : String(value);
    },
    set enctype(value) { var id = this._id; __jawn_dom_set_attr(id, 'enctype', String(value)); },
    get selectionStart() { var id = this._id;
      var raw = __jawn_dom_selection(id);
      return raw === null || raw === undefined ? null : JSON.parse(String(raw)).start;
    },
    get selectionEnd() { var id = this._id;
      var raw = __jawn_dom_selection(id);
      return raw === null || raw === undefined ? null : JSON.parse(String(raw)).end;
    },
    set selectionStart(value) { var id = this._id;
      var end = this.selectionEnd;
      __jawn_dom_set_selection(id, Number(value), end === null ? Number(value) : end);
    },
    set selectionEnd(value) { var id = this._id;
      var start = this.selectionStart;
      __jawn_dom_set_selection(id, start === null ? 0 : start, Number(value));
    },
    setSelectionRange: function (start, end) { var id = this._id;
      return !!__jawn_dom_set_selection(id, Number(start), Number(end));
    },
    setRangeText: function (replacement, start, end) { var id = this._id;
      var current = __jawn_dom_selection(id);
      var range = current === null || current === undefined ? null : JSON.parse(String(current));
      var from = start === undefined ? (range ? range.start : 0) : Number(start);
      var to = end === undefined ? (range ? range.end : from) : Number(end);
      return !!__jawn_dom_set_range_text(id, String(replacement), from, to);
    },
    get contentEditable() { var id = this._id;
      var value = __jawn_dom_get_attr(id, 'contenteditable');
      if (value === null || value === undefined) return 'inherit';
      return String(value) === '' ? 'true' : String(value);
    },
    set contentEditable(value) { var id = this._id; __jawn_dom_set_attr(id, 'contenteditable', String(value)); },
    get isContentEditable() { var id = this._id; return !!__jawn_dom_is_contenteditable(id); },
    setPointerCapture: function (pointerId) { var id = this._id;
      return !!__jawn_dom_set_pointer_capture(id, Number(pointerId) || 0);
    },
    releasePointerCapture: function (pointerId) { var id = this._id;
      return !!__jawn_dom_release_pointer_capture(id, Number(pointerId) || 0);
    },
    hasPointerCapture: function (pointerId) { var id = this._id;
      return !!__jawn_dom_has_pointer_capture(id, Number(pointerId) || 0);
    },
    select: function () { var id = this._id; return !!__jawn_dom_select_all(id); },
    get compositionText() { var id = this._id;
      var text = __jawn_dom_composition_text(id);
      return text === null || text === undefined ? '' : String(text);
    },
    insertText: function (text) { var id = this._id; return !!__jawn_dom_insert_text(id, String(text)); },
    deleteBackward: function () { var id = this._id; return !!__jawn_dom_delete_backward(id); },
    deleteForward: function () { var id = this._id; return !!__jawn_dom_delete_forward(id); },
    startComposition: function () { var id = this._id; return !!__jawn_dom_composition_start(id); },
    updateComposition: function (text) { var id = this._id; return !!__jawn_dom_composition_update(id, String(text)); },
    commitComposition: function (text) { var id = this._id; return !!__jawn_dom_composition_commit(id, String(text)); },
    cancelComposition: function () { var id = this._id; return !!__jawn_dom_composition_cancel(id); }
  };

  function kindOf(id) { return String(__jawn_dom_kind(id)); }

  function wrap(id) {
    // A null/undefined host result (querySelector miss, no form owner, no
    // active element, ...) must stay null: Number(null) is 0, which would
    // otherwise manufacture the DOCUMENT wrapper and poison collections
    // built from the result (job 00000420).
    if (id === null || id === undefined || id === '' || id === false) return null;
    var n = Number(id);
    if (!isFinite(n) || n < 0) return null;
    id = Math.floor(n);
    if (wrappers[id]) return wrappers[id];
    var node = { _id: id };
    /* Canvas elements own a jawn-web CanvasHub backing when page script asks
       for a 2D context; the `data-jawn-canvas` attribute lets layout paint the
       pixels into the element's box. */
    var __jawnTag = '';
    try { __jawnTag = String(__jawn_dom_tag(id) || '').toLowerCase(); } catch (e) { __jawnTag = ''; }
    if (__jawnTag === 'canvas') {
      node._canvasId = undefined;
      node._ctx = null;
      Object.defineProperty(node, 'width', {
        get: function () {
          var value = Number(__jawn_dom_get_attr(id, 'width'));
          return isFinite(value) && value > 0 ? value : 300;
        },
        set: function (value) {
          var w = Math.max(1, Math.floor(Number(value) || 1));
          // Reassigning the current size is a backing-store clear (flushCanvas),
          // not a layout change: skip the attribute write so the DOM revision
          // stays put and the host takes its canvas-only path instead of
          // relaying out the whole page (job 00000981).
          if (w !== node.width) { __jawn_dom_set_attr(id, 'width', String(w)); }
          if (node._canvasId !== undefined && globalThis.jawnosCanvas) {
            var h = Number(__jawn_dom_get_attr(id, 'height')) || 150;
            globalThis.jawnosCanvas.resize(node._canvasId, w, h);
          }
        }
      });
      Object.defineProperty(node, 'height', {
        get: function () {
          var value = Number(__jawn_dom_get_attr(id, 'height'));
          return isFinite(value) && value > 0 ? value : 150;
        },
        set: function (value) {
          var h = Math.max(1, Math.floor(Number(value) || 1));
          // Same as width: a same-size reassignment clears without relayout.
          if (h !== node.height) { __jawn_dom_set_attr(id, 'height', String(h)); }
          if (node._canvasId !== undefined && globalThis.jawnosCanvas) {
            var w = Number(__jawn_dom_get_attr(id, 'width')) || 300;
            globalThis.jawnosCanvas.resize(node._canvasId, w, h);
          }
        }
      });
      node.getContext = function (type) {
        if (String(type) !== '2d') { return null; }
        if (!node._ctx) {
          if (!globalThis.jawnosCanvas) { return null; }
          var w = node.width;
          var h = node.height;
          var backing = globalThis.jawnosCanvas.create(w, h);
          node._canvasId = backing._id;
          node._ctx = backing.getContext('2d');
          node._ctx.canvas = node;
          __jawn_dom_set_attr(id, 'data-jawn-canvas', String(node._canvasId));
          __jawn_dom_set_attr(id, 'width', String(w));
          __jawn_dom_set_attr(id, 'height', String(h));
        }
        return node._ctx;
      };
    }
    Object.setPrototypeOf(node, nodeProto);
    wrappers[id] = node;
    return node;
  }

  function handlerFor(id, type) {
    var list = listeners[id + ':' + type];
    return list && list.length ? list[0].fn : null;
  }

  function setHandler(id, type, fn) {
    var key = id + ':' + type;
    if (typeof fn !== 'function') {
      delete listeners[key];
      return;
    }
    listeners[key] = [{ fn: fn, capture: false, once: false }];
  }

  function expandNodes(items) {
    var out = [];
    for (var i = 0; i < items.length; i++) {
      var item = items[i];
      if (item === null || item === undefined) continue;
      if (item._fragment) {
        var kids = JSON.parse(String(__jawn_dom_children(item._id))).map(wrap);
        for (var j = 0; j < kids.length; j++) out.push(kids[j]);
      } else {
        out.push(item);
      }
    }
    return out;
  }

  function imageInfo(id) {
    try {
      if (typeof __jawn_dom_image_info === 'function') {
        return JSON.parse(String(__jawn_dom_image_info(id))) || {};
      }
    } catch (error) { }
    return { complete: true, width: 0, height: 0 };
  }
  function imageDimension(id, name) {
    var attr = __jawn_dom_get_attr(id, name);
    if (attr !== null && attr !== undefined && String(attr) !== '') {
      var value = parseInt(String(attr), 10);
      if (!isNaN(value)) { return value; }
    }
    var info = imageInfo(id);
    return name === 'width' ? (Number(info.width) || 0) : (Number(info.height) || 0);
  }

  function camelToDash(name) {
    var s = String(name);
    var out = '';
    for (var i = 0; i < s.length; i++) {
      var ch = s.charAt(i);
      var code = s.charCodeAt(i);
      out += (code >= 65 && code <= 90) ? '-' + ch.toLowerCase() : ch;
    }
    return out;
  }

  function dashToCamel(name) {
    var s = String(name);
    var out = '';
    for (var i = 0; i < s.length; i++) {
      var ch = s.charAt(i);
      if (ch === '-' && i + 1 < s.length) {
        out += s.charAt(++i).toUpperCase();
      } else {
        out += ch;
      }
    }
    return out;
  }

  function helperInvalidate(id, attr) {
    var a = String(attr).toLowerCase();
    if (a === 'class') {
      var c = classLists[id];
      if (c && c._invalidate) c._invalidate();
    } else if (a === 'style') {
      var s = styles[id];
      if (s && s._invalidate) s._invalidate();
    }
  }

  function classListFor(id) {
    var cacheRaw;
    var cacheTokens;
    function tokens() {
      var raw = __jawn_dom_get_attr(id, 'class');
      var text = raw === null || raw === undefined ? '' : String(raw);
      if (cacheTokens === undefined || text !== cacheRaw) {
        cacheRaw = text;
        cacheTokens = JSON.parse(String(__jawn_dom_class_list(id)));
      }
      return cacheTokens;
    }
    function invalidate() { cacheRaw = undefined; cacheTokens = undefined; }
    function join(list) {
      invalidate();
      __jawn_dom_set_attr(id, 'class', list.join(' '));
    }
    return {
      _invalidate: invalidate,
      get length() { return tokens().length; },
      get value() {
        var value = __jawn_dom_get_attr(id, 'class');
        return value === null || value === undefined ? '' : String(value);
      },
      set value(value) { invalidate(); __jawn_dom_set_attr(id, 'class', String(value)); },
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
        var list = tokens();
        var keep = [];
        for (var j = 0; j < list.length; j++) {
          if (drop.indexOf(list[j]) < 0) keep.push(list[j]);
        }
        join(keep);
      },
      toggle: function (name, force) {
        var key = String(name).trim();
        if (!key) return false;
        invalidate();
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
    return 'data-' + camelToDash(key);
  }

  function keyFromDataAttr(attr) {
    return dashToCamel(String(attr).slice(5));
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

  function styleEntriesFor(style) {
    var raw = __jawn_dom_get_attr(style._id, 'style');
    var text = raw === null || raw === undefined ? '' : String(raw);
    if (style._styleEntries === undefined || style._styleRaw !== text) {
      style._styleRaw = text;
      style._styleEntries = parseStyleText(text);
    }
    return style._styleEntries;
  }

  function serializeStyle(entries) {
    return entries.map(function (entry) {
      return entry.name + ': ' + entry.value;
    }).join('; ');
  }

  var STYLE_PROPERTY_NAMES = [
    'background', 'backgroundColor', 'backgroundImage', 'backgroundPosition',
    'backgroundRepeat', 'backgroundSize', 'border', 'borderTop', 'borderRight',
    'borderBottom', 'borderLeft', 'borderColor', 'borderStyle', 'borderWidth',
    'borderRadius', 'borderTopLeftRadius', 'borderTopRightRadius',
    'borderBottomLeftRadius', 'borderBottomRightRadius', 'borderCollapse',
    'borderSpacing', 'boxSizing', 'boxShadow', 'bottom', 'clear', 'clip',
    'color', 'content', 'cursor', 'direction', 'display', 'float', 'cssFloat',
    'font', 'fontFamily', 'fontSize', 'fontStyle', 'fontWeight',
    'gridTemplateColumns', 'gridTemplateRows', 'height', 'left', 'letterSpacing',
    'lineHeight', 'listStyle', 'listStyleType', 'margin', 'marginTop',
    'marginRight', 'marginBottom', 'marginLeft', 'maxHeight', 'maxWidth',
    'minHeight', 'minWidth', 'opacity', 'outline', 'outlineColor',
    'outlineOffset', 'outlineStyle', 'outlineWidth', 'overflow', 'overflowX',
    'overflowY', 'padding', 'paddingTop', 'paddingRight', 'paddingBottom',
    'paddingLeft', 'pointerEvents', 'position', 'resize', 'right', 'tableLayout',
    'textAlign', 'textDecoration', 'textIndent', 'textOverflow', 'textShadow',
    'textTransform', 'top', 'transform', 'transition', 'verticalAlign',
    'visibility', 'whiteSpace', 'width', 'wordBreak', 'wordSpacing', 'wordWrap',
    'zIndex', 'flex', 'flexBasis', 'flexDirection', 'flexGrow', 'flexShrink',
    'flexWrap', 'justifyContent', 'alignItems', 'alignContent', 'alignSelf',
    'order', 'gap', 'rowGap', 'columnGap', 'userSelect', 'filter'
  ];

  function styleCssName(prop) {
    var name = String(prop);
    if (name === 'cssFloat' || name === 'float') return 'float';
    return camelToDash(name);
  }

  function styleCamelName(name) {
    return dashToCamel(String(name));
  }

  function styleEntries(id) {
    var raw = __jawn_dom_get_attr(id, 'style');
    return parseStyleText(raw === null || raw === undefined ? '' : String(raw));
  }

  function styleStore(id, list) {
    var cached = styles[id];
    if (cached && cached._invalidate) cached._invalidate();
    if (list.length) __jawn_dom_set_attr(id, 'style', serializeStyle(list));
    else if (__jawn_dom_has_attr(id, 'style')) __jawn_dom_remove_attr(id, 'style');
  }

  function styleFindCss(list, css) {
    var key = String(css).trim().toLowerCase();
    for (var i = 0; i < list.length; i++) {
      if (list[i].name.toLowerCase() === key) return i;
    }
    return -1;
  }

  function styleFind(list, name) {
    return styleFindCss(list, styleCssName(name));
  }

  var styleProto = {
    get cssText() {
      var value = __jawn_dom_get_attr(this._id, 'style');
      return value === null || value === undefined ? '' : String(value);
    },
    set cssText(value) { this._invalidate(); __jawn_dom_set_attr(this._id, 'style', String(value)); },
    _invalidate: function () { this._styleEntries = undefined; this._styleRaw = undefined; },
    getPropertyValue: function (name) {
      var list = styleEntriesFor(this);
      var at = styleFind(list, name);
      return at < 0 ? '' : list[at].value;
    },
    _getCss: function (css) {
      var list = styleEntriesFor(this);
      var at = styleFindCss(list, css);
      return at < 0 ? '' : list[at].value;
    },
    setProperty: function (name, value, priority) {
      var key = styleCssName(name).trim().toLowerCase();
      if (!key) return;
      this._defineProperty(key);
      var list = styleEntriesFor(this);
      var at = styleFindCss(list, key);
      var text = value === null || value === undefined ? '' : String(value).trim();
      if (!text) {
        if (at >= 0) list.splice(at, 1);
        styleStore(this._id, list);
        return;
      }
      if (priority && String(priority).toLowerCase() === 'important'
          && text.toLowerCase().indexOf('!important') < 0) {
        text += ' !important';
      }
      if (at >= 0) list[at] = { name: key, value: text };
      else list.push({ name: key, value: text });
      styleStore(this._id, list);
    },
    removeProperty: function (name) {
      var list = styleEntriesFor(this);
      var at = styleFind(list, name);
      if (at < 0) return '';
      var old = list[at].value;
      list.splice(at, 1);
      styleStore(this._id, list);
      return old;
    },
    _defineProperty: function (cssName) {
      var camel = styleCamelName(cssName);
      if (camel === 'cssText' || camel === '_id' || camel === '_defineProperty') return;
      if (Object.prototype.hasOwnProperty.call(this, camel)) return;
      if (camel in styleProto) return;
      Object.defineProperty(this, camel, {
        configurable: true,
        enumerable: true,
        get: function () { return this.getPropertyValue(cssName); },
        set: function (value) { this.setProperty(cssName, value); }
      });
    },
    toString: function () { return this.cssText; }
  };

  // jawnjs has no Proxy, so define the common camelCase CSS properties on the
  // shared prototype; unusual names get an own accessor when setProperty sees
  // them, and any name already in the style attribute is defined on access.
  for (var styleNameIndex = 0; styleNameIndex < STYLE_PROPERTY_NAMES.length; styleNameIndex++) {
    (function (camel) {
      var css = styleCssName(camel);
      Object.defineProperty(styleProto, camel, {
        configurable: true,
        enumerable: true,
        get: function () { return this._getCss(css); },
        set: function (value) { this.setProperty(css, value); }
      });
    })(STYLE_PROPERTY_NAMES[styleNameIndex]);
  }

  function styleFor(id) {
    var style = Object.create(styleProto);
    Object.defineProperty(style, '_id', { value: id, enumerable: false });
    Object.defineProperty(style, '_styleEntries', { value: undefined, writable: true, enumerable: false, configurable: true });
    Object.defineProperty(style, '_styleRaw', { value: undefined, writable: true, enumerable: false, configurable: true });
    var existing = styleEntries(id);
    for (var i = 0; i < existing.length; i++) style._defineProperty(existing[i].name);
    return style;
  }

  function Event(type, init) {
    init = init || {};
    this.type = String(type);
    this.timeStamp = init.timeStamp === undefined ? 0 : Number(init.timeStamp);
    this.isTrusted = init.isTrusted === true;
    this.bubbles = init.bubbles === true;
    this.cancelable = init.cancelable === true;
    this.detail = init.detail;
    this.key = init.key === undefined || init.key === null ? "" : String(init.key);
    this.inputType = init.inputType === undefined || init.inputType === null ? "" : String(init.inputType);
    this.data = init.data === undefined ? null : init.data;
    this.shiftKey = !!init.shiftKey;
    this.ctrlKey = !!init.ctrlKey;
    this.altKey = !!init.altKey;
    this.metaKey = !!init.metaKey;
    this.button = init.button === undefined ? 0 : Number(init.button);
    this.buttons = init.buttons === undefined ? 0 : Number(init.buttons);
    this.clientX = Number(init.clientX || 0);
    this.clientY = Number(init.clientY || 0);
    this.offsetX = init.offsetX === undefined ? 0 : Number(init.offsetX);
    this.offsetY = init.offsetY === undefined ? 0 : Number(init.offsetY);
    this.pageX = init.pageX === undefined ? this.clientX : Number(init.pageX);
    this.pageY = init.pageY === undefined ? this.clientY : Number(init.pageY);
    this.screenX = Number(init.screenX || 0);
    this.screenY = Number(init.screenY || 0);
    this.deltaX = Number(init.deltaX || 0);
    this.deltaY = Number(init.deltaY || 0);
    this.pointerId = init.pointerId === undefined ? 0 : Number(init.pointerId);
    this.pointerType = init.pointerType === undefined ? "" : String(init.pointerType);
    this.isPrimary = !!init.isPrimary;
    this.relatedTarget = init.relatedTarget === undefined ? null : init.relatedTarget;
    this.submitter = init.submitter === undefined ? null : init.submitter;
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
    var list = listeners[key];
    if (!list || list.length === 0) return;
    list = list.slice();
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

  function invokeInline(nodeId, event) {
    if (typeof __jawn_dom_inline_handlers_allowed !== 'function' ||
        !__jawn_dom_inline_handlers_allowed()) return;
    var code = __jawn_dom_inline_handler(nodeId, String(event.type));
    if (code === null || code === undefined || String(code).trim() === '') return;
    try {
      var handler = new Function('event', 'with (this) { ' + String(code) + '\n}');
      handler.call(wrap(nodeId), event);
    } catch (error) {
      if (typeof __jawn_console === 'function') {
        __jawn_console('error', 'inline handler: ' + String(error && error.message || error));
      }
    }
  }

  function dispatch(targetId, event, fromNative, precomputedPath) {
    if (!event || typeof event !== 'object') event = new Event(String(event));
    if (typeof event.type !== 'string') event.type = String(event.type || '');
    event.target = wrap(targetId);
    // offset/page coordinates (job 00000660): offset from the target's
    // border box, scaled by backing-store/CSS ratio for canvas targets
    // so canvas press code lands in backing pixels.
    if (typeof event.clientX === 'number' && event.target) {
      try {
        var rect = event.target.getBoundingClientRect ? event.target.getBoundingClientRect() : null;
        if (rect) {
          var scaleX = 1, scaleY = 1;
          if (event.target.tagName === 'CANVAS') {
            if (rect.width > 0 && event.target.width) scaleX = event.target.width / rect.width;
            if (rect.height > 0 && event.target.height) scaleY = event.target.height / rect.height;
          }
          event.offsetX = (event.clientX - rect.left) * scaleX;
          event.offsetY = (event.clientY - rect.top) * scaleY;
        }
        var scrollX = typeof globalThis.scrollX === 'number' ? globalThis.scrollX : 0;
        var scrollY = typeof globalThis.scrollY === 'number' ? globalThis.scrollY : 0;
        event.pageX = event.clientX + scrollX;
        event.pageY = event.clientY + scrollY;
      } catch (e) {}
    }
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
    var path = precomputedPath || [];
    if (!precomputedPath) {
      var current = Number(targetId);
      while (isFinite(current) && current >= 0) {
        path.push(current);
        current = Number(__jawn_dom_parent(current));
      }
    }
    for (var i = path.length - 1; i > 0; i--) {
      invoke(path[i], event, 'capture');
      if (event._stopped) break;
    }
    if (!event._stopped) invoke(path[0], event, 'target');
    if (!event._stopped) invokeInline(path[0], event);
    if (!event._stopped && event.bubbles === true) {
      for (var j = 1; j < path.length; j++) {
        invoke(path[j], event, 'bubble');
        if (event._stopped) break;
      }
    }
    if (!fromNative) {
      var mods = (event.shiftKey ? 1 : 0) | (event.ctrlKey ? 2 : 0)
        | (event.altKey ? 4 : 0) | (event.metaKey ? 8 : 0);
      var related = event.relatedTarget && event.relatedTarget._id !== undefined
        ? Number(event.relatedTarget._id) : null;
      var submitter = event.submitter && event.submitter._id !== undefined
        ? Number(event.submitter._id) : null;
      var nativeAllowed = __jawn_dom_dispatch_native(
        targetId,
        event.type,
        event.bubbles === true,
        event.cancelable === true,
        event.detail === undefined || event.detail === null ? null : String(event.detail),
        event.key === undefined || event.key === null ? null : String(event.key),
        mods,
        event.inputType === undefined || event.inputType === null ? null : String(event.inputType),
        event.data === undefined || event.data === null ? null : String(event.data),
        Number(event.button || 0),
        Number(event.buttons || 0),
        Number(event.clientX || 0),
        Number(event.clientY || 0),
        Number(event.screenX || 0),
        Number(event.screenY || 0),
        Number(event.deltaX || 0),
        Number(event.deltaY || 0),
        event.pointerId === undefined || event.pointerId === null ? null : Number(event.pointerId),
        event.pointerType === undefined || event.pointerType === null ? null : String(event.pointerType),
        event.isPrimary === undefined ? null : !!event.isPrimary,
        related,
        submitter
      );
      if (!nativeAllowed) event.defaultPrevented = true;
    }
    return !event.defaultPrevented;
  }

  globalThis.__jawn_dom_dispatch_js = function (nodeId, type, bubbles, cancelable, detail,
      key, modifiers, inputType, data, button, buttons, clientX, clientY, screenX, screenY,
      deltaX, deltaY, pointerId, pointerType, isPrimary, relatedTarget, submitter,
      timeStamp, isTrusted) {
    // Path walk first: an event with no listener on its ancestor path and no
    // inline handler does nothing, so skip building the Event, the offset rect
    // and the invoke loops (job 00001118). The path is reused by dispatch().
    var eventType = String(type);
    var lower = eventType.toLowerCase();
    var path = [];
    var listening = false;
    var walk = Number(nodeId);
    while (isFinite(walk) && walk >= 0) {
      path.push(walk);
      if (!listening) {
        var at = listeners[walk + ':' + lower];
        if (at && at.length > 0) listening = true;
      }
      walk = Number(__jawn_dom_parent(walk));
    }
    if (!listening) {
      var inlineCode = null;
      if (typeof __jawn_dom_inline_handlers_allowed === 'function' &&
          __jawn_dom_inline_handlers_allowed()) {
        inlineCode = __jawn_dom_inline_handler(Number(nodeId), eventType);
      }
      if (inlineCode === null || inlineCode === undefined || String(inlineCode).trim() === '') {
        return true;
      }
    }
    var init = { bubbles: !!bubbles, cancelable: !!cancelable };
    if (timeStamp !== undefined && timeStamp !== null) init.timeStamp = Number(timeStamp);
    init.isTrusted = isTrusted === true;
    if (detail !== undefined && detail !== null) init.detail = detail;
    if (key !== undefined && key !== null) init.key = String(key);
    var mods = Number(modifiers) || 0;
    init.shiftKey = (mods & 1) !== 0;
    init.ctrlKey = (mods & 2) !== 0;
    init.altKey = (mods & 4) !== 0;
    init.metaKey = (mods & 8) !== 0;
    if (inputType !== undefined && inputType !== null) init.inputType = String(inputType);
    if (data !== undefined && data !== null) init.data = String(data);
    if (button !== undefined && button !== null) init.button = Number(button);
    if (buttons !== undefined && buttons !== null) init.buttons = Number(buttons);
    if (clientX !== undefined && clientX !== null) init.clientX = Number(clientX);
    if (clientY !== undefined && clientY !== null) init.clientY = Number(clientY);
    if (screenX !== undefined && screenX !== null) init.screenX = Number(screenX);
    if (screenY !== undefined && screenY !== null) init.screenY = Number(screenY);
    if (deltaX !== undefined && deltaX !== null) init.deltaX = Number(deltaX);
    if (deltaY !== undefined && deltaY !== null) init.deltaY = Number(deltaY);
    if (pointerId !== undefined && pointerId !== null) init.pointerId = Number(pointerId);
    if (pointerType !== undefined && pointerType !== null) init.pointerType = String(pointerType);
    if (isPrimary !== undefined && isPrimary !== null) init.isPrimary = !!isPrimary;
    if (relatedTarget !== undefined && relatedTarget !== null && Number(relatedTarget) >= 0) {
      init.relatedTarget = wrap(Number(relatedTarget));
    }
    if (submitter !== undefined && submitter !== null && Number(submitter) >= 0) {
      init.submitter = wrap(Number(submitter));
    }
    return dispatch(Number(nodeId), new Event(eventType, init), true, path);
  };
  (function () {
    var nav = globalThis.navigator;
    if (nav === undefined || nav === null) { nav = globalThis.navigator = {}; }
    var env = JSON.parse(String(__jawn_dom_environment()));
    if (nav.userAgent === undefined) { nav.userAgent = env.userAgent; }
    if (nav.language === undefined) { nav.language = env.language; }
    if (nav.platform === undefined) { nav.platform = env.platform; }
  })();
  globalThis.console = {
    log: function () { __jawn_console('log', Array.prototype.join.call(arguments, ' ')); },
    info: function () { __jawn_console('info', Array.prototype.join.call(arguments, ' ')); },
    warn: function () { __jawn_console('warn', Array.prototype.join.call(arguments, ' ')); },
    error: function () { __jawn_console('error', Array.prototype.join.call(arguments, ' ')); },
    debug: function () { __jawn_console('debug', Array.prototype.join.call(arguments, ' ')); }
  };

  var document = wrap(DOCUMENT);
  document.createElement = function (tag) { return wrap(__jawn_dom_create_element(String(tag))); };
  document.createElementNS = function (namespace, tag) {
    var node = wrap(__jawn_dom_create_element(String(tag)));
    try {
      Object.defineProperty(node, 'namespaceURI', {
        get: function () { return namespace === undefined || namespace === null ? null : String(namespace); },
        enumerable: true
      });
    } catch (error) {}
    return node;
  };
  document.createRange = function () { return new Range(); };
  document.createTextNode = function (text) { return wrap(__jawn_dom_create_text(String(text))); };
  document.createComment = function (text) { return wrap(__jawn_dom_create_comment(String(text))); };
  document.createDocumentFragment = function () {
    var fragment = wrap(__jawn_dom_create_element('#fragment'));
    fragment._fragment = true;
    return fragment;
  };
  // Hit testing for page code (the manager's side dock, notes, the Guide
  // conversation and window-share host use elementsFromPoint). It mirrors the
  // pointer hit test: the deepest laid-out element containing the point,
  // then its ancestors up to the root.
  document.elementsFromPoint = function (x, y) {
    var out = [];
    var px = Number(x), py = Number(y);
    if (!isFinite(px) || !isFinite(py)) return out;
    if (typeof __jawn_dom_elements_from_point !== 'function') return out;
    var ids = [];
    try {
      ids = JSON.parse(String(__jawn_dom_elements_from_point(px, py) || '[]')) || [];
    } catch (error) { ids = []; }
    for (var i = 0; i < ids.length; i++) out.push(wrap(ids[i]));
    return out;
  };
  document.elementFromPoint = function (x, y) {
    var stack = document.elementsFromPoint(x, y);
    return stack.length ? stack[0] : null;
  };
  document.implementation = {
    createHTMLDocument: function (title) {
      var head = document.createElement('head');
      var body = document.createElement('body');
      return {
        nodeType: 9,
        nodeName: '#document',
        title: title === undefined ? '' : String(title),
        head: head,
        body: body,
        documentElement: document.createElement('html'),
        createElement: function (tag) { return document.createElement(tag); },
        createTextNode: function (text) { return document.createTextNode(text); },
        createComment: function (text) { return document.createComment(text); },
        createDocumentFragment: function () { return document.createDocumentFragment(); },
        querySelector: function (selector) { return document.querySelector(selector); },
        querySelectorAll: function (selector) { return document.querySelectorAll(selector); }
      };
    }
  };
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
  var readyState = 'loading';
  Object.defineProperty(document, 'readyState', {
    get: function () { return readyState; },
    enumerable: true
  });
  globalThis.__jawn_set_ready_state = function (state) { readyState = String(state); };
  Object.defineProperty(document, 'hidden', {
    get: function () { return !__jawn_dom_visible(); },
    enumerable: true
  });
  Object.defineProperty(document, 'visibilityState', {
    get: function () { return __jawn_dom_visible() ? 'visible' : 'hidden'; },
    enumerable: true
  });
  Object.defineProperty(document, 'cookie', {
    get: function () {
      if (typeof __jawn_cookie_header !== 'function') return '';
      return String(__jawn_cookie_header());
    },
    set: function (value) {
      if (typeof __jawn_cookie_set !== 'function') return;
      __jawn_cookie_set(String(value));
    },
    enumerable: true
  });
  Object.defineProperty(document, 'defaultView', {
    get: function () { return globalThis.window; },
    enumerable: true
  });
  Object.defineProperty(document, 'baseURI', {
    get: function () {
      try {
        return globalThis.location && globalThis.location.href ? String(globalThis.location.href) : '';
      } catch (e) { return ''; }
    },
    enumerable: true
  });

  var selectionState = function () {
    return JSON.parse(String(__jawn_selection_state()));
  };
  function Range() {
    this.startContainer = null;
    this.startOffset = 0;
    this.endContainer = null;
    this.endOffset = 0;
  }
  Object.defineProperty(Range.prototype, 'collapsed', {
    get: function () {
      return this.startContainer === this.endContainer && this.startOffset === this.endOffset;
    }
  });
  Range.prototype.setStart = function (node, offset) {
    this.startContainer = node; this.startOffset = Number(offset) || 0;
  };
  Range.prototype.setEnd = function (node, offset) {
    this.endContainer = node; this.endOffset = Number(offset) || 0;
  };
  Range.prototype.selectNodeContents = function (node) {
    var id = Number(node._id);
    var kind = kindOf(id);
    var end = (kind === 'text' || kind === 'comment')
      ? String(__jawn_dom_text_content(id)).length
      : Number(__jawn_dom_child_count(id));
    this.startContainer = node; this.startOffset = 0;
    this.endContainer = node; this.endOffset = end;
  };
  Range.prototype.selectNode = function (node) {
    var parentId = Number(__jawn_dom_parent(Number(node._id)));
    if (!isFinite(parentId) || parentId < 0) return;
    var parent = wrap(parentId);
    var kids = JSON.parse(String(__jawn_dom_children(parentId)));
    var index = kids.indexOf(Number(node._id));
    this.startContainer = parent; this.startOffset = index >= 0 ? index : 0;
    this.endContainer = parent; this.endOffset = index >= 0 ? index + 1 : 0;
  };
  Range.prototype.cloneRange = function () {
    var copy = new Range();
    copy.startContainer = this.startContainer; copy.startOffset = this.startOffset;
    copy.endContainer = this.endContainer; copy.endOffset = this.endOffset;
    return copy;
  };
  Range.prototype.detach = function () {};
  Range.prototype.toString = function () {
    if (!this.startContainer || !this.endContainer) return '';
    var raw = __jawn_range_text(
      Number(this.startContainer._id), this.startOffset,
      Number(this.endContainer._id), this.endOffset);
    return raw === null || raw === undefined ? '' : String(raw);
  };

  var selectionObject = {
    get anchorNode() { return wrap(selectionState().anchorNode); },
    get anchorOffset() { return Number(selectionState().anchorOffset); },
    get focusNode() { return wrap(selectionState().focusNode); },
    get focusOffset() { return Number(selectionState().focusOffset); },
    get isCollapsed() { return !!selectionState().collapsed; },
    get rangeCount() { return 1; },
    toString: function () { return String(selectionState().text); },
    collapse: function (node, offset) {
      var id = node && node._id !== undefined ? Number(node._id) : DOCUMENT;
      return !!__jawn_selection_collapse(id, Number(offset) || 0);
    },
    extend: function (node, offset) {
      var id = node && node._id !== undefined ? Number(node._id) : DOCUMENT;
      return !!__jawn_selection_extend(id, Number(offset) || 0);
    },
    selectAllChildren: function (node) {
      return !!(node && node._id !== undefined && __jawn_selection_select_children(Number(node._id)));
    },
    getRangeAt: function (index) {
      if (Number(index) !== 0) throw new RangeError('only one range');
      var state = selectionState();
      var range = new Range();
      range.startContainer = wrap(state.anchorNode);
      range.startOffset = state.anchorOffset;
      range.endContainer = wrap(state.focusNode);
      range.endOffset = state.focusOffset;
      return range;
    },
    addRange: function (range) {
      if (!range || !range.startContainer || !range.endContainer) return;
      __jawn_selection_set(
        Number(range.startContainer._id), Number(range.startOffset),
        Number(range.endContainer._id), Number(range.endOffset));
    },
    removeRange: function (range) { __jawn_selection_clear(); },
    removeAllRanges: function () { __jawn_selection_clear(); }
  };
  globalThis.getSelection = function () { return selectionObject; };
  document.getSelection = function () { return selectionObject; };
  Object.defineProperty(document, 'designMode', {
    get: function () { return __jawn_dom_design_mode() ? 'on' : 'off'; },
    set: function (value) { __jawn_dom_set_design_mode(String(value).toLowerCase() === 'on'); },
    enumerable: true
  });
  document.execCommand = function (command, showUI, value) {
    var active = __jawn_dom_active_element();
    var target = active === null || active === undefined || Number(active) < 0
      ? Number(__jawn_dom_body()) : Number(active);
    if (!isFinite(target) || target < 0) target = DOCUMENT;
    return !!__jawn_dom_exec_command(target, String(command), value === undefined ? '' : String(value));
  };
  document.hasFocus = function () { return !!__jawn_dom_has_focus(); };

  var location = JSON.parse(String(__jawn_dom_location()));
  globalThis.window = globalThis;
  globalThis.self = globalThis;
  globalThis.document = document;
  globalThis.location = location;
  globalThis.Event = Event;
  globalThis.CustomEvent = CustomEvent;
  function FormData(form) {
    if (!(this instanceof FormData)) throw new TypeError('FormData requires new');
    this._entries = [];
    if (form && form._id !== undefined) {
      var raw = __jawn_dom_form_entries(Number(form._id));
      var pairs = raw === null || raw === undefined ? [] : JSON.parse(String(raw));
      for (var i = 0; i < pairs.length; i++) {
        this._entries.push([String(pairs[i][0]), String(pairs[i][1])]);
      }
    }
  }
  FormData.prototype.append = function (name, value) {
    this._entries.push([String(name), String(value)]);
  };
  FormData.prototype.set = function (name, value) {
    var key = String(name);
    var replaced = false;
    var next = [];
    for (var i = 0; i < this._entries.length; i++) {
      if (this._entries[i][0] === key) {
        if (!replaced) {
          next.push([key, String(value)]);
          replaced = true;
        }
      } else {
        next.push(this._entries[i]);
      }
    }
    if (!replaced) next.push([key, String(value)]);
    this._entries = next;
  };
  FormData.prototype.get = function (name) {
    var key = String(name);
    for (var i = 0; i < this._entries.length; i++) {
      if (this._entries[i][0] === key) return this._entries[i][1];
    }
    return null;
  };
  FormData.prototype.getAll = function (name) {
    var key = String(name);
    var out = [];
    for (var i = 0; i < this._entries.length; i++) {
      if (this._entries[i][0] === key) out.push(this._entries[i][1]);
    }
    return out;
  };
  FormData.prototype.has = function (name) { return this.get(name) !== null; };
  FormData.prototype.delete = function (name) {
    var key = String(name);
    this._entries = this._entries.filter(function (entry) { return entry[0] !== key; });
  };
  FormData.prototype.keys = function () {
    return this._entries.map(function (entry) { return entry[0]; });
  };
  FormData.prototype.values = function () {
    return this._entries.map(function (entry) { return entry[1]; });
  };
  FormData.prototype.entries = function () {
    return this._entries.map(function (entry) { return [entry[0], entry[1]]; });
  };
  FormData.prototype.forEach = function (callback) {
    for (var i = 0; i < this._entries.length; i++) {
      callback.call(this._entries[i], this._entries[i][1], this._entries[i][0], this);
    }
  };
  globalThis.FormData = FormData;

  var mutationObservers = [];
  var nextObserverToken = 1;
  function MutationObserver(callback) {
    if (!(this instanceof MutationObserver)) throw new TypeError('MutationObserver requires new');
    this._callback = callback;
    this._token = nextObserverToken++;
    this._disconnected = false;
    mutationObservers.push(this);
  }
  MutationObserver.prototype.observe = function (target, options) {
    if (!target || target._id === undefined) throw new TypeError('observe target is not a Node');
    options = options || {};
    this._disconnected = false;
    var filter = Array.isArray(options.attributeFilter) ? options.attributeFilter.join(',') : '';
    __jawn_mo_observe(
      this._token, Number(target._id),
      !!options.childList, !!options.attributes, !!options.characterData,
      !!options.subtree, !!options.attributeOldValue, !!options.characterDataOldValue, filter);
    var self = this;
    if (typeof Promise === 'function' && Promise.resolve) {
      Promise.resolve().then(function () {
        if (self._disconnected) return;
        var records = self.takeRecords();
        if (records.length && typeof self._callback === 'function') {
          self._callback.call(self, records, self);
        }
      });
    }
  };
  MutationObserver.prototype.disconnect = function () {
    this._disconnected = true;
    __jawn_mo_disconnect(this._token);
    var at = mutationObservers.indexOf(this);
    if (at >= 0) mutationObservers.splice(at, 1);
  };
  MutationObserver.prototype.takeRecords = function () {
    if (this._disconnected) return [];
    var raw = __jawn_mo_take(this._token);
    var list = raw === null || raw === undefined ? [] : JSON.parse(String(raw));
    return list.map(function (record) {
      return {
        type: record.type,
        target: wrap(record.target),
        addedNodes: (record.addedNodes || []).map(function (nodeId) { return wrap(nodeId); }),
        removedNodes: (record.removedNodes || []).map(function (nodeId) { return wrap(nodeId); }),
        attributeName: record.attributeName === null || record.attributeName === undefined
          ? null : String(record.attributeName),
        oldValue: record.oldValue === null || record.oldValue === undefined
          ? null : String(record.oldValue)
      };
    });
  };
  globalThis.MutationObserver = MutationObserver;
  globalThis.window.document = document;
  globalThis.window.location = location;
  // A CSSStyleDeclaration-like view over the computed JSON: direct camelCase
  // properties (style.display, style.color) plus getPropertyValue for kebab
  // names and custom properties (`--thejawn-white`). persona_face.js and the
  // Guide companion call getPropertyValue on getComputedStyle().
  function computedStyleApi(values) {
    values = (values && typeof values === 'object') ? values : {};
    function cssKey(name) {
      var key = String(name === null || name === undefined ? '' : name).trim();
      if (!key) return '';
      if (key.indexOf('--') === 0) return key;
      return key.replace(/-([a-z])/g, function (m, c) { return c.toUpperCase(); });
    }
    function read(key) {
      if (Object.prototype.hasOwnProperty.call(values, key)) {
        var value = values[key];
        return value === null || value === undefined ? '' : String(value);
      }
      return '';
    }
    var api = {
      getPropertyValue: function (name) {
        var key = cssKey(name);
        if (!key) return '';
        var direct = read(key);
        if (direct !== '') return direct;
        if (key !== key.toLowerCase()) {
          var lower = read(key.toLowerCase());
          if (lower !== '') return lower;
        }
        return '';
      },
      getPropertyPriority: function () { return ''; },
      setProperty: function () {},
      removeProperty: function () { return ''; },
      item: function (index) {
        var keys = Object.keys(values);
        var at = Number(index);
        return at >= 0 && at < keys.length ? keys[at] : '';
      },
      toString: function () { return String(api.cssText || ''); }
    };
    var keys = Object.keys(values);
    for (var i = 0; i < keys.length; i++) {
      var name = keys[i];
      if (!(name in api)) api[name] = values[name];
    }
    try {
      Object.defineProperty(api, 'length', {
        get: function () { return Object.keys(values).length; },
        enumerable: false
      });
    } catch (error) {}
    return api;
  }
  globalThis.getComputedStyle = function (element) {
    if (!element || element._id === undefined) return computedStyleApi({});
    try {
      return computedStyleApi(JSON.parse(String(__jawn_dom_computed_style(element._id))));
    } catch (error) {
      return computedStyleApi({});
    }
  };
  // Media queries (prefers-reduced-motion, viewport bounds, hover/pointer):
  // the host evaluates the same MediaQuery rules the CSS viewport filter uses.
  globalThis.matchMedia = function (query) {
    var text = String(query === null || query === undefined ? '' : query);
    var matches = false;
    if (typeof __jawn_match_media === 'function') {
      try {
        matches = !!(JSON.parse(String(__jawn_match_media(text) || '{}')).matches);
      } catch (error) { matches = false; }
    }
    return {
      media: text,
      matches: matches,
      onchange: null,
      addListener: function () {},
      removeListener: function () {},
      addEventListener: function () {},
      removeEventListener: function () {},
      dispatchEvent: function () { return false; }
    };
  };
  Object.defineProperty(globalThis, 'innerWidth', {
    get: function () { return Number(JSON.parse(String(__jawn_dom_viewport())).width); },
    enumerable: true,
    configurable: true
  });
  Object.defineProperty(globalThis, 'innerHeight', {
    get: function () { return Number(JSON.parse(String(__jawn_dom_viewport())).height); },
    enumerable: true,
    configurable: true
  });
  // ---- Web Animations API (Element.animate) -----------------------------
  // The Manager's window emerge and half-snap motions animate transform and
  // opacity with el.animate(); this shim samples the keyframes on
  // requestAnimationFrame and writes the sampled values to the element's
  // inline style, matching Chromium's timing, fill and cancel behaviour for
  // those properties.
  var WAAPI_EASING = {
    linear: [0, 0, 1, 1],
    ease: [0.25, 0.1, 0.25, 1],
    'ease-in': [0.42, 0, 1, 1],
    'ease-out': [0, 0, 0.58, 1],
    'ease-in-out': [0.42, 0, 0.58, 1]
  };

  function waapiBezier(x1, y1, x2, y2, x) {
    if (x <= 0) return 0;
    if (x >= 1) return 1;
    function sample(a, b, u) {
      var inv = 1 - u;
      return 3 * inv * inv * u * a + 3 * inv * u * u * b + u * u * u;
    }
    var low = 0;
    var high = 1;
    var u = x;
    for (var i = 0; i < 32; i++) {
      var guess = sample(x1, x2, u);
      if (Math.abs(guess - x) < 1e-6) break;
      if (guess < x) low = u;
      else high = u;
      u = (low + high) / 2;
    }
    return sample(y1, y2, u);
  }

  function waapiEase(easing, t) {
    t = t < 0 ? 0 : (t > 1 ? 1 : t);
    if (typeof easing !== 'string' || !easing) return t;
    var text = easing.trim().toLowerCase();
    var points = WAAPI_EASING[text];
    if (points) return waapiBezier(points[0], points[1], points[2], points[3], t);
    if (text.indexOf('cubic-bezier(') === 0 && text.charAt(text.length - 1) === ')') {
      var inner = text.slice(13, -1).split(',');
      if (inner.length === 4) {
        var v = [];
        for (var i = 0; i < 4; i++) v.push(parseFloat(inner[i]));
        if (isFinite(v[0]) && isFinite(v[1]) && isFinite(v[2]) && isFinite(v[3])) {
          return waapiBezier(v[0], v[1], v[2], v[3], t);
        }
      }
    }
    return t;
  }

  function waapiNumber(value) {
    var n = parseFloat(value);
    return isFinite(n) ? n : 0;
  }

  function waapiParseTransform(value) {
    var text = String(value === null || value === undefined ? '' : value).trim().toLowerCase();
    if (!text || text === 'none') return [];
    var out = [];
    var re = /([a-z-]+)\(([^)]*)\)/g;
    var match;
    while ((match = re.exec(text))) {
      var fn = match[1];
      var parts = match[2].split(',');
      var args = [];
      for (var i = 0; i < parts.length; i++) {
        var raw = parts[i].trim();
        if (raw) args.push(waapiNumber(raw));
      }
      if (fn === 'translate' || fn === 'translatex' || fn === 'translatey') {
        var tx = fn === 'translatey' ? 0 : (args[0] || 0);
        var ty = fn === 'translatex' ? 0 : (fn === 'translatey' ? (args[0] || 0) : (args[1] || 0));
        out.push({ fn: 'translate', args: [tx, ty] });
      } else if (fn === 'scale' || fn === 'scalex' || fn === 'scaley') {
        var sx = fn === 'scaley' ? 1 : (args.length ? args[0] : 1);
        var sy = fn === 'scalex' ? 1 : (args.length > 1 ? args[1] : sx);
        out.push({ fn: 'scale', args: [sx, sy] });
      } else if (fn === 'rotate') {
        out.push({ fn: 'rotate', args: [args[0] || 0] });
      }
    }
    return out;
  }

  function waapiIdentityArgs(fn) {
    if (fn === 'translate') return [0, 0];
    if (fn === 'scale') return [1, 1];
    return [0];
  }

  function waapiInterpolateTransform(a, b, t) {
    var left = waapiParseTransform(a);
    var right = waapiParseTransform(b);
    var len = Math.max(left.length, right.length);
    if (!len) return 'none';
    var parts = [];
    for (var i = 0; i < len; i++) {
      var l = left[i];
      var r = right[i];
      if (!l) l = { fn: r.fn, args: waapiIdentityArgs(r.fn) };
      if (!r) r = { fn: l.fn, args: waapiIdentityArgs(l.fn) };
      if (l.fn !== r.fn) return t < 0.5 ? String(a === undefined || a === null ? 'none' : a) : String(b === undefined || b === null ? 'none' : b);
      var identity = waapiIdentityArgs(l.fn);
      var args = [];
      for (var j = 0; j < l.args.length; j++) {
        var av = l.args[j];
        var bv = j < r.args.length ? r.args[j] : identity[j];
        args.push(Math.round((av + (bv - av) * t) * 1000) / 1000);
      }
      if (l.fn === 'translate') parts.push('translate(' + args[0] + 'px, ' + args[1] + 'px)');
      else if (l.fn === 'scale') parts.push('scale(' + args[0] + ', ' + args[1] + ')');
      else parts.push('rotate(' + args[0] + 'deg)');
    }
    return parts.join(' ');
  }

  function waapiNormalizeFrames(keyframes) {
    var list = [];
    var entries = (keyframes && keyframes.length !== undefined) ? keyframes : [];
    for (var i = 0; i < entries.length; i++) {
      var entry = entries[i] || {};
      var offset = (entry.offset !== undefined && entry.offset !== null)
        ? Number(entry.offset)
        : (entries.length > 1 ? i / (entries.length - 1) : 0);
      list.push({
        offset: isFinite(offset) ? offset : 0,
        transform: entry.transform,
        opacity: entry.opacity
      });
    }
    list.sort(function (a, b) { return a.offset - b.offset; });
    return list;
  }

  function waapiSample(frames, baseTransform, baseOpacity, easing, progress) {
    if (!frames.length) return null;
    var position = progress < 0 ? 0 : (progress > 1 ? 1 : progress);
    var resolved = [];
    if (frames[0].offset > 0) {
      resolved.push({ offset: 0, transform: baseTransform, opacity: baseOpacity });
    }
    for (var i = 0; i < frames.length; i++) {
      var f = frames[i];
      resolved.push({
        offset: f.offset,
        transform: (f.transform === undefined || f.transform === null) ? baseTransform : String(f.transform),
        opacity: (f.opacity === undefined || f.opacity === null) ? baseOpacity : Number(f.opacity)
      });
    }
    var lastFrame = frames[frames.length - 1];
    if (lastFrame.offset < 1) {
      resolved.push({ offset: 1, transform: baseTransform, opacity: baseOpacity });
    }
    if (position <= resolved[0].offset) return resolved[0];
    var last = resolved[resolved.length - 1];
    if (position >= last.offset) return last;
    for (var k = 0; k + 1 < resolved.length; k++) {
      var a = resolved[k];
      var b = resolved[k + 1];
      if (position >= a.offset && position <= b.offset) {
        var span = b.offset - a.offset;
        var local = span <= 0 ? 1 : (position - a.offset) / span;
        var eased = waapiEase(easing, local);
        return {
          offset: position,
          transform: waapiInterpolateTransform(a.transform, b.transform, eased),
          opacity: a.opacity + (b.opacity - a.opacity) * eased
        };
      }
    }
    return last;
  }

  function waapiAnimate(nodeId, keyframes, options) {
    var opts = (typeof options === 'number') ? { duration: options } : (options || {});
    var duration = Math.max(0, Number(opts.duration === undefined ? 0 : opts.duration) || 0);
    var delay = Number(opts.delay || 0) || 0;
    var easing = opts.easing || 'linear';
    var fill = opts.fill || 'none';
    var style = styleFor(nodeId);
    var originalTransform = style.getPropertyValue('transform');
    var originalOpacity = style.getPropertyValue('opacity');
    var baseTransform = originalTransform || 'none';
    var baseOpacity = (originalOpacity === '' || originalOpacity === null || originalOpacity === undefined)
      ? 1 : waapiNumber(originalOpacity);
    var anim = {
      _finished: false,
      _cancelled: false,
      _startTime: null,
      _elapsed: 0,
      _frames: waapiNormalizeFrames(keyframes),
      currentTime: 0,
      playbackRate: 1,
      playState: 'running',
      onfinish: null,
      oncancel: null
    };
    var finishedResolve = null;
    if (typeof Promise === 'function') {
      anim.finished = new Promise(function (resolve) { finishedResolve = resolve; });
    }
    anim.effect = {
      getTiming: function () {
        return {
          duration: duration, delay: delay, easing: easing, fill: fill,
          iterations: 1, direction: 'normal'
        };
      },
      getKeyframes: function () {
        var out = [];
        for (var i = 0; i < anim._frames.length; i++) {
          var f = anim._frames[i];
          var entry = { offset: f.offset, computedOffset: f.offset };
          if (f.transform !== undefined && f.transform !== null) entry.transform = String(f.transform);
          if (f.opacity !== undefined && f.opacity !== null) entry.opacity = String(f.opacity);
          out.push(entry);
        }
        return out;
      },
      setKeyframes: function (next) {
        anim._frames = waapiNormalizeFrames(next);
        waapiApply(anim, anim._elapsed);
      }
    };
    function clearApplied() {
      if (originalTransform) style.setProperty('transform', originalTransform);
      else style.removeProperty('transform');
      if (originalOpacity !== '' && originalOpacity !== null && originalOpacity !== undefined) {
        style.setProperty('opacity', originalOpacity);
      } else {
        style.removeProperty('opacity');
      }
    }
    function waapiApply(self, elapsed) {
      var active = elapsed - delay;
      if (active < 0) {
        if (fill === 'backwards' || fill === 'both') {
          var first = waapiSample(self._frames, baseTransform, baseOpacity, easing, 0);
          if (first) {
            if (first.transform !== undefined) style.setProperty('transform', first.transform);
            if (first.opacity !== undefined && isFinite(first.opacity)) style.setProperty('opacity', String(first.opacity));
          }
        }
        return;
      }
      if (duration <= 0 || active >= duration) {
        if (fill === 'forwards' || fill === 'both') {
          var end = waapiSample(self._frames, baseTransform, baseOpacity, easing, 1);
          if (end) {
            if (end.transform !== undefined) style.setProperty('transform', end.transform);
            if (end.opacity !== undefined && isFinite(end.opacity)) style.setProperty('opacity', String(end.opacity));
          }
        } else {
          clearApplied();
        }
        return;
      }
      var value = waapiSample(self._frames, baseTransform, baseOpacity, easing, active / duration);
      if (value) {
        if (value.transform !== undefined) style.setProperty('transform', value.transform);
        if (value.opacity !== undefined && isFinite(value.opacity)) style.setProperty('opacity', String(value.opacity));
      }
    }
    function schedule() {
      if (typeof requestAnimationFrame === 'function') requestAnimationFrame(tick);
      else if (typeof setTimeout === 'function') setTimeout(function () { tick(Date.now()); }, 16);
    }
    function tick(timestamp) {
      if (anim._finished || anim._cancelled) return;
      if (anim._startTime === null) anim._startTime = timestamp;
      var rate = Number(anim.playbackRate);
      if (!isFinite(rate) || rate <= 0) rate = 1;
      var elapsed = (timestamp - anim._startTime) * rate;
      anim._elapsed = elapsed;
      anim.currentTime = elapsed;
      waapiApply(anim, elapsed);
      if (elapsed >= delay + duration) {
        anim._finished = true;
        anim.currentTime = delay + duration;
        anim.playState = 'finished';
        if (typeof anim.onfinish === 'function') { try { anim.onfinish(); } catch (e) {} }
        if (finishedResolve) { try { finishedResolve(anim); } catch (e) {} }
        return;
      }
      schedule();
    }
    anim.cancel = function () {
      if (anim._cancelled || anim._finished) return;
      anim._cancelled = true;
      anim.playState = 'idle';
      clearApplied();
      if (typeof anim.oncancel === 'function') { try { anim.oncancel(); } catch (e) {} }
      if (finishedResolve) { try { finishedResolve(anim); } catch (e) {} }
    };
    anim.finish = function () {
      anim._finished = true;
      anim.currentTime = delay + duration;
      anim.playState = 'finished';
      waapiApply(anim, delay + duration);
      if (typeof anim.onfinish === 'function') { try { anim.onfinish(); } catch (e) {} }
      if (finishedResolve) { try { finishedResolve(anim); } catch (e) {} }
    };
    waapiApply(anim, 0);
    schedule();
    return anim;
  }

  // Bridge for the native jQuery-compatible core (A4.8): ids -> wrappers.
  globalThis.__jawn_wrap = wrap;
  globalThis.__jawn_window_target = true;
  globalThis.addEventListener = function (type, listener, options) {
    if (typeof listener !== 'function') return;
    var capture = typeof options === 'boolean' ? options : !!(options && options.capture);
    var once = !!(options && options.once);
    var key = DOCUMENT + ':' + String(type).toLowerCase();
    var list = listeners[key] || (listeners[key] = []);
    list.push({ fn: listener, capture: capture, once: once });
  };
  globalThis.removeEventListener = function (type, listener, options) {
    var capture = typeof options === 'boolean' ? options : !!(options && options.capture);
    var key = DOCUMENT + ':' + String(type).toLowerCase();
    var list = listeners[key];
    if (!list) return;
    listeners[key] = list.filter(function (entry) {
      return entry.fn !== listener || entry.capture !== capture;
    });
  };
  globalThis.dispatchEvent = function (event) {
    return dispatch(DOCUMENT, event);
  };
  Object.defineProperty(globalThis, 'scrollX', {
    get: function () { return Number(JSON.parse(String(__jawn_dom_scroll(scrollRoot()))).left); },
    enumerable: true
  });
  Object.defineProperty(globalThis, 'scrollY', {
    get: function () { return Number(JSON.parse(String(__jawn_dom_scroll(scrollRoot()))).top); },
    enumerable: true
  });
  function scrollRoot() {
    var root = Number(__jawn_dom_document_element());
    return isFinite(root) && root >= 0 ? root : DOCUMENT;
  }
  globalThis.scrollTo = function (left, top) {
    if (left && typeof left === 'object') {
      top = left.top;
      left = left.left;
    }
    __jawn_dom_set_scroll(scrollRoot(), Number(left) || 0, Number(top) || 0);
  };
  globalThis.scrollBy = function (dx, dy) {
    if (dx && typeof dx === 'object') {
      dy = dx.top;
      dx = dx.left;
    }
    __jawn_dom_set_scroll(
      scrollRoot(), globalThis.scrollX + (Number(dx) || 0), globalThis.scrollY + (Number(dy) || 0));
  };
  Object.defineProperty(globalThis, 'pageXOffset', {
    get: function () { return globalThis.scrollX; },
    enumerable: true
  });
  Object.defineProperty(globalThis, 'pageYOffset', {
    get: function () { return globalThis.scrollY; },
    enumerable: true
  });
  var screenInfo = JSON.parse(String(__jawn_dom_viewport()));
  globalThis.screen = {
    width: Number(screenInfo.width),
    height: Number(screenInfo.height),
    availWidth: Number(screenInfo.width),
    availHeight: Number(screenInfo.height),
    colorDepth: 24,
    pixelDepth: 24
  };
  Object.defineProperty(globalThis, 'devicePixelRatio', {
    get: function () { return 1; },
    enumerable: true
  });
  Object.defineProperty(globalThis, 'outerWidth', {
    get: function () { return globalThis.innerWidth; },
    enumerable: true
  });
  Object.defineProperty(globalThis, 'outerHeight', {
    get: function () { return globalThis.innerHeight; },
    enumerable: true
  });
})();
"#;

/// Links host functions to a live `Dom` for the duration of a script turn.
#[derive(Clone)]
pub(crate) struct DomSlot {
    pointer: Arc<Mutex<Option<usize>>>,
    /// Page thread that owns the raw pointer (A4.9.3).
    thread: std::thread::ThreadId,
}

impl DomSlot {
    fn new(dom: &mut Dom) -> DomSlot {
        DomSlot {
            pointer: Arc::new(Mutex::new(Some((dom as *mut Dom) as usize))),
            thread: std::thread::current().id(),
        }
    }

    fn clear(&self) {
        if let Ok(mut pointer) = self.pointer.lock() {
            *pointer = None;
        }
    }

    /// Re-link an existing slot (whose host functions and shim are already
    /// installed) to the live DOM for one later turn (dynamic scripts/events).
    pub(crate) fn link(&self, dom: &mut Dom) -> DomLink {
        if let Ok(mut pointer) = self.pointer.lock() {
            *pointer = Some((dom as *mut Dom) as usize);
        }
        DomLink { slot: self.clone() }
    }

    fn with_dom<R>(
        &self,
        action: impl FnOnce(&mut Dom) -> Result<R, JsError>,
    ) -> Result<R, JsError> {
        if std::thread::current().id() != self.thread {
            return Err(JsError::with_name(
                "SecurityError",
                "DOM host function is main-thread-only; refused off the page thread",
            ));
        }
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

/// Clears the DOM link when a later-turn link ends.
pub(crate) struct DomLink {
    slot: DomSlot,
}

impl Drop for DomLink {
    fn drop(&mut self) {
        self.slot.clear();
    }
}

/// Clears the DOM link when the script turn ends (including on an error).
pub(crate) struct DomBindingGuard {
    slot: DomSlot,
}

impl DomBindingGuard {
    /// The slot the installed host functions and shim use, so a later turn can
    /// re-link it without re-installing the shim (which would reset listeners).
    pub(crate) fn slot(&self) -> DomSlot {
        self.slot.clone()
    }
}
impl Drop for DomBindingGuard {
    fn drop(&mut self) {
        self.slot.clear();
    }
}

fn validity_json(state: &crate::forms::ValidityState) -> String {
    format!(
        "{{\"valid\":{},\"valueMissing\":{},\"typeMismatch\":{},\"patternMismatch\":{},\"tooLong\":{},\"tooShort\":{},\"rangeUnderflow\":{},\"rangeOverflow\":{},\"stepMismatch\":{},\"badInput\":{},\"customError\":{}}}",
        state.valid(),
        state.value_missing,
        state.type_mismatch,
        state.pattern_mismatch,
        state.too_long,
        state.too_short,
        state.range_underflow,
        state.range_overflow,
        state.step_mismatch,
        state.bad_input,
        state.custom_error
    )
}

fn node_validity(dom: &Dom, node: NodeId) -> Option<bool> {
    if dom.tag(node) == Some("form") {
        dom.form_validity(node)
    } else {
        dom.control_validity(node)
    }
}

fn node_validity_state(dom: &Dom, node: NodeId) -> Option<crate::forms::ValidityState> {
    if dom.tag(node) == Some("form") {
        let valid = dom.form_validity(node)?;
        let mut state = crate::forms::ValidityState {
            value_missing: false,
            type_mismatch: false,
            pattern_mismatch: false,
            too_long: false,
            too_short: false,
            range_underflow: false,
            range_overflow: false,
            step_mismatch: false,
            bad_input: false,
            custom_error: false,
        };
        if !valid {
            // A form's flags mirror its first invalid control's first failure.
            if let Some(control) = dom.validate_form(node).into_iter().next() {
                if let Some(first) = dom.validity(control) {
                    state = first;
                }
            }
        }
        return Some(state);
    }
    dom.validity(node)
}

fn arg_str(args: &[JsValue], index: usize, what: &str) -> Result<String, JsError> {
    let value = args
        .get(index)
        .and_then(JsValue::as_str)
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))?;
    if value.len() > MAX_BINDING_STRING_BYTES {
        return Err(JsError::new(format!(
            "{what} exceeds {MAX_BINDING_STRING_BYTES} bytes"
        )));
    }
    if value.as_bytes().contains(&0) {
        return Err(JsError::new(format!("{what} contains a NUL byte")));
    }
    Ok(value.to_string())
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

fn arg_scroll(args: &[JsValue], index: usize) -> i32 {
    let number = args
        .get(index)
        .and_then(JsValue::as_f64)
        .filter(|value| value.is_finite())
        .unwrap_or(0.0);
    number.round().clamp(0.0, i32::MAX as f64) as i32
}

/// A viewport point in pixels; negative and fractional values are kept (a
/// point above or left of the viewport simply hits nothing).
fn arg_point(args: &[JsValue], index: usize) -> i32 {
    let number = args
        .get(index)
        .and_then(JsValue::as_f64)
        .filter(|value| value.is_finite())
        .unwrap_or(0.0);
    number
        .round()
        .clamp(i32::MIN as f64, i32::MAX as f64) as i32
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

fn mutation_records_json(records: &[crate::dom::MutationRecord]) -> String {
    let mut out = String::from("[");
    for (index, record) in records.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push_str("{\"type\":");
        let kind = match record.kind {
            crate::dom::MutationKind::ChildList => "childList",
            crate::dom::MutationKind::Attributes => "attributes",
            crate::dom::MutationKind::CharacterData => "characterData",
        };
        push_json_string(&mut out, kind);
        out.push_str(",\"target\":");
        out.push_str(&record.target.to_string());
        out.push_str(",\"addedNodes\":");
        out.push_str(&ids_json(&record.added));
        out.push_str(",\"removedNodes\":");
        out.push_str(&ids_json(&record.removed));
        out.push_str(",\"attributeName\":");
        match &record.attribute_name {
            Some(name) => push_json_string(&mut out, name),
            None => out.push_str("null"),
        }
        out.push_str(",\"oldValue\":");
        match &record.old_value {
            Some(value) => push_json_string(&mut out, value),
            None => out.push_str("null"),
        }
        out.push('}');
    }
    out.push(']');
    out
}

fn form_entries_json(entries: &[(String, String)]) -> String {
    let mut out = String::from("[");
    for (index, (name, value)) in entries.iter().enumerate() {
        if index > 0 {
            out.push(',');
        }
        out.push('[');
        push_json_string(&mut out, name);
        out.push(',');
        push_json_string(&mut out, value);
        out.push(']');
    }
    out.push(']');
    out
}

fn selection_state_json(dom: &Dom) -> String {
    let selection = dom.document_selection();
    let mut out = String::from("{\"anchorNode\":");
    out.push_str(&selection.anchor.node.to_string());
    out.push_str(",\"anchorOffset\":");
    out.push_str(&selection.anchor.offset.to_string());
    out.push_str(",\"focusNode\":");
    out.push_str(&selection.focus.node.to_string());
    out.push_str(",\"focusOffset\":");
    out.push_str(&selection.focus.offset.to_string());
    out.push_str(",\"collapsed\":");
    out.push_str(if selection.is_collapsed() { "true" } else { "false" });
    out.push_str(",\"text\":");
    push_json_string(&mut out, &dom.selection_text());
    out.push('}');
    out
}

fn strings_json(values: &[String]) -> String {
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

fn string_args(args: &[JsValue], what: &str) -> Result<Vec<String>, JsError> {
    let mut values = Vec::new();
    for index in 1..args.len() {
        values.push(arg_str(args, index, what)?);
    }
    Ok(values)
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
    let Some(parsed) = compile_selector(selector) else {
        return Vec::new();
    };
    scoped_nodes(dom, root)
        .into_iter()
        .filter(|&node| dom.is_element(node) && dom.matches_compiled(node, &parsed))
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
                // Every DOM host callback enters the shared re-entrancy guard
                // (A4.5) before it can touch the live DOM.
                crate::hardening::with_host_boundary(args, 0, usize::MAX, |arguments| {
                    let $args = arguments.values();
                    slot.with_dom(|$dom| $body)
                })
            }),
        )?;
    }};
}

// A4.8 native jQuery-compatible core: nested here so it can share the DOM
// slot, host-boundary macro and selector helpers without widening lib.rs.
#[path = "jquery.rs"]
mod jquery;

pub use jquery::{capability_report as jquery_capability_report, JQUERY_VERSION};

/// Install the DOM host functions + shim for one script turn. The returned
/// guard must outlive the script evaluation; dropping it unlinks the DOM.
pub(crate) fn install_dom_host_functions(
    dom: &mut Dom,
    url: &str,
    runtime: &mut dyn JsRuntime,
) -> Result<DomBindingGuard, JsError> {
    install_dom_host_functions_with_policy_and_console(dom, url, runtime, false, None, None, None)
}

/// Install the DOM bindings with the script policy's inline-handler decision
/// (A4.1): `on*` attributes run only when the policy allows inline handlers.
pub(crate) fn install_dom_host_functions_with_policy(
    dom: &mut Dom,
    url: &str,
    runtime: &mut dyn JsRuntime,
    allow_inline_handlers: bool,
) -> Result<DomBindingGuard, JsError> {
    install_dom_host_functions_with_policy_and_console(
        dom,
        url,
        runtime,
        allow_inline_handlers,
        None,
        None,
        None,
    )
}

/// Install the DOM host functions + shim with the inline-handler policy, the
/// page console sink (privacy-filtered, rate-limited; A4.4) and the layout
/// context for `getBoundingClientRect`/`getComputedStyle` (A4.3).
pub(crate) fn install_dom_host_functions_with_policy_and_console(
    dom: &mut Dom,
    url: &str,
    runtime: &mut dyn JsRuntime,
    allow_inline_handlers: bool,
    console: Option<ConsoleLog>,
    layout: Option<LayoutBindings>,
    jquery_policy: Option<&JQueryPolicy>,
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
            Box::new(move |args| {
                crate::hardening::with_host_boundary(args, 0, 0, |_| {
                    Ok(JsValue::String(location_text.clone()))
                })
            }),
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
    dom_host!(runtime, slot, "__jawn_dom_next_sibling", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(node_id_or_none(dom.next_sibling(node)))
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
    dom_host!(runtime, slot, "__jawn_dom_insert_adjacent_html", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let position = arg_str(args, 1, "position")?;
        let html = arg_str(args, 2, "HTML")?;
        dom.insert_adjacent_html(node, &position, &html)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Undefined)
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
        dom.try_create_element(&tag)
            .map(|node| JsValue::Number(node as f64))
            .map_err(|error| JsError::new(error.to_string()))
    });
    dom_host!(runtime, slot, "__jawn_dom_create_text", |dom, args| {
        let text = arg_str(args, 0, "text")?;
        dom.try_create_text(&text)
            .map(|node| JsValue::Number(node as f64))
            .map_err(|error| JsError::new(error.to_string()))
    });
    dom_host!(runtime, slot, "__jawn_dom_create_comment", |dom, args| {
        let text = arg_str(args, 0, "text")?;
        dom.try_create_comment(&text)
            .map(|node| JsValue::Number(node as f64))
            .map_err(|error| JsError::new(error.to_string()))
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
        // Compile the selector once and reuse the matcher on every ancestor
        // (job 00001138: delegated click dispatch calls closest per handler).
        let Some(parsed) = compile_selector(&selector) else {
            return Ok(JsValue::Number(-1.0));
        };
        let mut current = Some(node);
        while let Some(id) = current {
            if dom.is_element(id) && dom.matches_compiled(id, &parsed) {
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
    dom_host!(runtime, slot, "__jawn_dom_selection", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(match dom.selection(node) {
            Some(selection) => JsValue::String(format!(
                "{{\"start\":{},\"end\":{}}}",
                selection.start, selection.end
            )),
            None => JsValue::Null,
        })
    });
    dom_host!(runtime, slot, "__jawn_dom_set_selection", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let start = arg_id(args, 1, "selection start")?;
        let end = arg_id(args, 2, "selection end")?;
        Ok(JsValue::Bool(dom.set_selection(node, start, end)))
    });
    dom_host!(runtime, slot, "__jawn_dom_select_all", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.select_all(node)))
    });
    dom_host!(runtime, slot, "__jawn_selection_state", |dom, _args| {
        Ok(JsValue::String(selection_state_json(dom)))
    });
    dom_host!(runtime, slot, "__jawn_selection_set", |dom, args| {
        let anchor_node = arg_id(args, 0, "anchor node")?;
        let anchor_offset = arg_id(args, 1, "anchor offset")?;
        let focus_node = arg_id(args, 2, "focus node")?;
        let focus_offset = arg_id(args, 3, "focus offset")?;
        Ok(JsValue::Bool(dom.set_document_selection(
            crate::selection::SelectionPoint::new(anchor_node, anchor_offset),
            crate::selection::SelectionPoint::new(focus_node, focus_offset),
        )))
    });
    dom_host!(runtime, slot, "__jawn_selection_collapse", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let offset = arg_id(args, 1, "offset")?;
        Ok(JsValue::Bool(dom.collapse_document_selection(node, offset)))
    });
    dom_host!(runtime, slot, "__jawn_selection_extend", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let offset = arg_id(args, 1, "offset")?;
        Ok(JsValue::Bool(dom.extend_document_selection(node, offset)))
    });
    dom_host!(runtime, slot, "__jawn_selection_select_children", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.select_all_children(node)))
    });
    dom_host!(runtime, slot, "__jawn_selection_select_all", |dom, _args| {
        Ok(JsValue::Bool(dom.select_all_document()))
    });
    dom_host!(runtime, slot, "__jawn_selection_clear", |dom, _args| {
        Ok(JsValue::Bool(dom.clear_document_selection()))
    });
    let js_observers: Arc<Mutex<std::collections::HashMap<u64, crate::dom::MutationObserverId>>> =
        Arc::new(Mutex::new(std::collections::HashMap::new()));
    let js_observers_observe = Arc::clone(&js_observers);
    dom_host!(runtime, slot, "__jawn_mo_observe", |dom, args| {
        let token = arg_id(args, 0, "observer token")? as u64;
        let target = arg_id(args, 1, "observer target")?;
        if let Some(old) = js_observers_observe
            .lock()
            .ok()
            .and_then(|map| map.get(&token).copied())
        {
            dom.remove_mutation_observer(old);
        }
        let mut init = crate::dom::MutationObserverInit::new();
        if arg_bool(args, 2) {
            init = init.child_list();
        }
        if arg_bool(args, 3) {
            init = init.attributes();
            if arg_bool(args, 6) {
                init = init.attribute_old_value();
            }
            let filter = args.get(8).and_then(JsValue::as_str).unwrap_or("");
            let names: Vec<String> = filter
                .split(',')
                .map(|name| name.trim().to_ascii_lowercase())
                .filter(|name| !name.is_empty())
                .collect();
            let borrowed: Vec<&str> = names.iter().map(String::as_str).collect();
            if !borrowed.is_empty() {
                init = init.attribute_filter(&borrowed);
            }
        }
        if arg_bool(args, 4) {
            init = init.character_data();
            if arg_bool(args, 7) {
                init = init.character_data_old_value();
            }
        }
        if arg_bool(args, 5) {
            init = init.subtree();
        }
        let id = dom.add_mutation_observer(target, init, |_records, _dom| {});
        if let Ok(mut map) = js_observers_observe.lock() {
            map.insert(token, id);
        }
        Ok(JsValue::Undefined)
    });
    let js_observers_disconnect = Arc::clone(&js_observers);
    dom_host!(runtime, slot, "__jawn_mo_disconnect", |dom, args| {
        let token = arg_id(args, 0, "observer token")? as u64;
        if let Some(id) = js_observers_disconnect
            .lock()
            .ok()
            .and_then(|mut map| map.remove(&token))
        {
            dom.remove_mutation_observer(id);
        }
        Ok(JsValue::Bool(true))
    });
    let js_observers_take = Arc::clone(&js_observers);
    dom_host!(runtime, slot, "__jawn_mo_take", |dom, args| {
        let token = arg_id(args, 0, "observer token")? as u64;
        let id = js_observers_take
            .lock()
            .ok()
            .and_then(|map| map.get(&token).copied());
        let records = match id {
            Some(id) => dom.take_observer_records(id),
            None => Vec::new(),
        };
        Ok(JsValue::String(mutation_records_json(&records)))
    });
    dom_host!(runtime, slot, "__jawn_dom_form_entries", |dom, args| {
        let form = arg_id(args, 0, "form")?;
        let entries = dom.form_data(form);
        Ok(JsValue::String(form_entries_json(&entries)))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_range_text", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let replacement = arg_str(args, 1, "replacement text")?;
        let start = arg_id(args, 2, "range start")?;
        let end = arg_id(args, 3, "range end")?;
        Ok(JsValue::Bool(dom.set_range_text(node, &replacement, start, end)))
    });
    dom_host!(runtime, slot, "__jawn_dom_is_contenteditable", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.is_contenteditable(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_pointer_capture", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let pointer_id = arg_id(args, 1, "pointer id")? as u32;
        Ok(JsValue::Bool(dom.set_pointer_capture(node, pointer_id)))
    });
    dom_host!(runtime, slot, "__jawn_dom_release_pointer_capture", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let pointer_id = arg_id(args, 1, "pointer id")? as u32;
        Ok(JsValue::Bool(dom.release_pointer_capture(node, pointer_id)))
    });
    dom_host!(runtime, slot, "__jawn_dom_has_pointer_capture", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let pointer_id = arg_id(args, 1, "pointer id")? as u32;
        Ok(JsValue::Bool(dom.has_pointer_capture(node, pointer_id)))
    });
    dom_host!(runtime, slot, "__jawn_range_text", |dom, args| {
        let start_node = arg_id(args, 0, "start node")?;
        let start_offset = arg_id(args, 1, "start offset")?;
        let end_node = arg_id(args, 2, "end node")?;
        let end_offset = arg_id(args, 3, "end offset")?;
        Ok(match dom.range_text(
            crate::selection::SelectionPoint::new(start_node, start_offset),
            crate::selection::SelectionPoint::new(end_node, end_offset),
        ) {
            Some(text) => JsValue::String(text),
            None => JsValue::Null,
        })
    });
    dom_host!(runtime, slot, "__jawn_dom_design_mode", |dom, _args| {
        Ok(JsValue::Bool(dom.design_mode()))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_design_mode", |dom, args| {
        dom.set_design_mode(arg_bool(args, 0));
        Ok(JsValue::Bool(true))
    });
    dom_host!(runtime, slot, "__jawn_dom_exec_command", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let command = arg_str(args, 1, "command")?;
        let value = args.get(2).and_then(JsValue::as_str).unwrap_or("");
        Ok(JsValue::Bool(dom.exec_command(node, &command, value)))
    });
    dom_host!(runtime, slot, "__jawn_dom_labels", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(ids_json(&dom.labels(node))))
    });
    dom_host!(runtime, slot, "__jawn_dom_default_value", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(dom.default_value(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_default_checked", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.default_checked(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_step_up", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let steps = args.get(1).and_then(JsValue::as_f64).unwrap_or(1.0) as i32;
        Ok(JsValue::Bool(dom.step_up(node, steps)))
    });
    dom_host!(runtime, slot, "__jawn_dom_step_down", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let steps = args.get(1).and_then(JsValue::as_f64).unwrap_or(1.0) as i32;
        Ok(JsValue::Bool(dom.step_down(node, steps)))
    });
    dom_host!(runtime, slot, "__jawn_dom_node_value", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(match dom.node_value(node) {
            Some(value) => JsValue::String(value),
            None => JsValue::Null,
        })
    });
    dom_host!(runtime, slot, "__jawn_dom_set_node_value", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let value = arg_str(args, 1, "node value")?;
        dom.set_node_value(node, &value)
            .map_err(|error| JsError::new(error.to_string()))?;
        Ok(JsValue::Undefined)
    });
    dom_host!(runtime, slot, "__jawn_dom_get_root_node", |dom, args| {
        let mut root = arg_id(args, 0, "node")?;
        while let Some(parent) = dom.parent(root) {
            root = parent;
        }
        Ok(JsValue::Number(root as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_contains", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let other = arg_id(args, 1, "other node")?;
        Ok(JsValue::Bool(dom.contains(node, other)))
    });
    dom_host!(runtime, slot, "__jawn_dom_is_equal_node", |dom, args| {
        let left = arg_id(args, 0, "node")?;
        let right = arg_id(args, 1, "other node")?;
        Ok(JsValue::Bool(dom.is_equal_node(left, right)))
    });
    dom_host!(runtime, slot, "__jawn_dom_compare_document_position", |dom, args| {
        let left = arg_id(args, 0, "node")?;
        let right = arg_id(args, 1, "other node")?;
        Ok(JsValue::Number(dom.compare_document_position(left, right) as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_normalize", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Number(dom.normalize(node) as f64))
    });
    dom_host!(runtime, slot, "__jawn_dom_has_focus", |dom, _args| {
        Ok(JsValue::Bool(dom.has_focus()))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_focus", |dom, args| {
        dom.set_focus(arg_bool(args, 0));
        Ok(JsValue::Bool(true))
    });
    dom_host!(runtime, slot, "__jawn_dom_insert_text", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let text = arg_str(args, 1, "inserted text")?;
        Ok(JsValue::Bool(dom.insert_text(node, &text)))
    });
    dom_host!(runtime, slot, "__jawn_dom_delete_backward", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.delete_backward(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_delete_forward", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.delete_forward(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_selected_values", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(strings_json(&dom.selected_values(node))))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_selected_values", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let values = string_args(args, "selected value")?;
        let borrowed: Vec<&str> = values.iter().map(String::as_str).collect();
        Ok(JsValue::Bool(dom.set_selected_values(node, &borrowed)))
    });
    dom_host!(runtime, slot, "__jawn_dom_files", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(strings_json(&dom.files(node))))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_files", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let names = string_args(args, "file name")?;
        let borrowed: Vec<&str> = names.iter().map(String::as_str).collect();
        Ok(JsValue::Bool(dom.set_files(node, &borrowed)))
    });
    dom_host!(runtime, slot, "__jawn_dom_validity", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(node_validity(dom, node).unwrap_or(true)))
    });
    dom_host!(runtime, slot, "__jawn_dom_validity_json", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(match node_validity_state(dom, node) {
            Some(state) => validity_json(&state),
            None => "{\"valid\":true}".to_string(),
        }))
    });
    dom_host!(runtime, slot, "__jawn_dom_validation_message", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::String(dom.validation_message(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_check_validity", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.check_validity(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_report_validity", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.report_validity(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_set_custom_validity", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let message = arg_str(args, 1, "validation message")?;
        Ok(JsValue::Bool(dom.set_custom_validity(node, &message)))
    });
    dom_host!(runtime, slot, "__jawn_dom_form_submit", |dom, args| {
        let form = arg_id(args, 0, "form")?;
        Ok(JsValue::Bool(dom.script_submit_form(form).is_some()))
    });
    dom_host!(runtime, slot, "__jawn_dom_form_request_submit", |dom, args| {
        let form = arg_id(args, 0, "form")?;
        let submitter = arg_optional_id(args, 1, "submitter")?;
        Ok(JsValue::Bool(dom.submit_form_with(form, submitter).is_some()))
    });
    dom_host!(runtime, slot, "__jawn_dom_form_reset", |dom, args| {
        let form = arg_id(args, 0, "form")?;
        Ok(JsValue::Bool(dom.reset_form(form)))
    });
    dom_host!(runtime, slot, "__jawn_dom_edit_value", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let value = arg_str(args, 1, "value")?;
        Ok(JsValue::Bool(dom.edit_value(node, value)))
    });
    dom_host!(runtime, slot, "__jawn_dom_commit_value", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.commit_value(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_composition_start", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.composition_start(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_composition_update", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let text = arg_str(args, 1, "composition text")?;
        Ok(JsValue::Bool(dom.composition_update(node, &text)))
    });
    dom_host!(runtime, slot, "__jawn_dom_composition_commit", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let text = arg_str(args, 1, "composition text")?;
        Ok(JsValue::Bool(dom.composition_commit(node, &text)))
    });
    dom_host!(runtime, slot, "__jawn_dom_composition_cancel", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(JsValue::Bool(dom.composition_cancel(node)))
    });
    dom_host!(runtime, slot, "__jawn_dom_composition_text", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        Ok(match dom.composition_text(node) {
            Some(text) => JsValue::String(text),
            None => JsValue::Null,
        })
    });
    dom_host!(runtime, slot, "__jawn_dom_dispatch_native", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let kind = arg_str(args, 1, "event type")?;
        let mut event = Event::new(&kind)
            .with_bubbles(arg_bool(args, 2))
            .with_cancelable(arg_bool(args, 3));
        if let Some(detail) = args.get(4).and_then(JsValue::as_str) {
            event = event.with_detail(detail.to_string());
        }
        if let Some(key) = args.get(5).and_then(JsValue::as_str) {
            event = event.with_key(key.to_string());
        }
        if let Some(bits) = args.get(6).and_then(JsValue::as_f64) {
            let bits = bits.max(0.0) as u16;
            event = event.with_modifiers(crate::events::Modifiers {
                shift: bits & 1 != 0,
                ctrl: bits & 2 != 0,
                alt: bits & 4 != 0,
                meta: bits & 8 != 0,
            });
        }
        if let Some(input_type) = args.get(7).and_then(JsValue::as_str) {
            event = event.with_input_type(input_type.to_string());
        }
        if let Some(data) = args.get(8).and_then(JsValue::as_str) {
            event = event.with_data(data.to_string());
        }
        if let Some(button) = args.get(9).and_then(JsValue::as_f64) {
            event = event.with_button(button as i16);
        }
        if let Some(buttons) = args.get(10).and_then(JsValue::as_f64) {
            event = event.with_buttons(buttons.max(0.0) as u16);
        }
        let number = |index: usize| args.get(index).and_then(JsValue::as_f64);
        if let (Some(x), Some(y)) = (number(11), number(12)) {
            event = event.with_client(x as i32, y as i32);
        }
        if let (Some(x), Some(y)) = (number(13), number(14)) {
            event = event.with_screen(x as i32, y as i32);
        }
        if let (Some(x), Some(y)) = (number(15), number(16)) {
            event = event.with_delta(x as i32, y as i32);
        }
        if let (Some(id), Some(kind)) = (
            number(17),
            args.get(18).and_then(JsValue::as_str),
        ) {
            let primary = args
                .get(19)
                .and_then(JsValue::as_bool)
                .unwrap_or(false);
            event = event.with_pointer(id.max(0.0) as u32, kind, primary);
        }
        if let Some(related) = number(20).filter(|value| *value >= 0.0) {
            event = event.with_related_target(related as crate::dom::NodeId);
        }
        if let Some(submitter) = number(21).filter(|value| *value >= 0.0) {
            event = event.with_submitter(submitter as crate::dom::NodeId);
        }
        let event = dom.dispatch_event(node, event);
        Ok(JsValue::Bool(!event.default_prevented))
    });
    runtime.define_host_function(
        "__jawn_dom_inline_handlers_allowed",
        Box::new(move |args| {
            crate::hardening::with_host_boundary(args, 0, 0, |_| {
                Ok(JsValue::Bool(allow_inline_handlers))
            })
        }),
    )?;
    {
        let visible_context = layout.clone();
        runtime.define_host_function(
            "__jawn_dom_visible",
            Box::new(move |args| {
                crate::hardening::with_host_boundary(args, 0, 0, |_| {
                    Ok(JsValue::Bool(match visible_context.as_ref() {
                        Some(context) => crate::layout_api::visible_json(context)
                            .contains("true"),
                        None => true,
                    }))
                })
            }),
        )?;
    }
    dom_host!(runtime, slot, "__jawn_dom_inline_handler", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let event_type = arg_str(args, 1, "event type")?.to_ascii_lowercase();
        let attr = format!("on{event_type}");
        Ok(match dom.attr(node, &attr) {
            Some(code) => JsValue::String(code.to_string()),
            None => JsValue::Null,
        })
    });
    runtime.define_host_function(
        "__jawn_dom_environment",
        Box::new(|args| {
            crate::hardening::with_host_boundary(args, 0, 0, |_| {
                Ok(JsValue::String(
                    "{\"userAgent\":\"jawn-web/0.1\",\"language\":\"en\",\"platform\":\"JawnOS\"}"
                        .to_string(),
                ))
            })
        }),
    )?;
    let console_log = console.clone();
    runtime.define_host_function(
        "__jawn_console",
        Box::new(move |args| {
            crate::hardening::with_host_boundary(args, 1, 2, |_| {
                let level_text = arg_str(args, 0, "console level")?;
                let level = ConsoleLevel::parse(&level_text)
                    .ok_or_else(|| JsError::new(format!("unknown console level: {level_text}")))?;
                let message = arg_str(args, 1, "console message")?;
                if let Some(log) = &console_log {
                    log.record(level, &message);
                }
                Ok(JsValue::Undefined)
            })
        }),
    )?;
    {
        let layout_context = layout.clone();
        dom_host!(runtime, slot, "__jawn_dom_bounding_rect", |dom, args| {
            let node = arg_id(args, 0, "node")?;
            Ok(JsValue::String(match layout_context.as_ref() {
                Some(context) => crate::layout_api::bounding_rect_json(dom, context, node),
                None => "{\"x\":0,\"y\":0,\"width\":0,\"height\":0,\"top\":0,\"left\":0,\"right\":0,\"bottom\":0}".to_string(),
            }))
        });
    }
    {
        let layout_context = layout.clone();
        dom_host!(runtime, slot, "__jawn_dom_client_metrics", |dom, args| {
            let node = arg_id(args, 0, "node")?;
            Ok(JsValue::String(match layout_context.as_ref() {
                Some(context) => crate::layout_api::client_metrics_json(dom, context, node),
                None => "{\"width\":0,\"height\":0}".to_string(),
            }))
        });
    }
    dom_host!(runtime, slot, "__jawn_dom_scroll", |dom, args| {
        let node = arg_id(args, 0, "node")?;
        let (left, top) = dom.scroll_offset(node);
        Ok(JsValue::String(format!("{{\"left\":{},\"top\":{}}}", left, top)))
    });
    {
        let layout_context = layout.clone();
        dom_host!(runtime, slot, "__jawn_dom_scroll_metrics", |dom, args| {
            let node = arg_id(args, 0, "node")?;
            Ok(JsValue::String(match layout_context.as_ref() {
                Some(context) => crate::layout_api::scroll_metrics_json(dom, context, node),
                None => "{\"width\":0,\"height\":0}".to_string(),
            }))
        });
    }
    {
        let layout_context = layout.clone();
        dom_host!(runtime, slot, "__jawn_dom_set_scroll", |dom, args| {
            let node = arg_id(args, 0, "node")?;
            let left = arg_scroll(args, 1);
            let top = arg_scroll(args, 2);
            let (left, top) = match layout_context.as_ref() {
                Some(context) => {
                    crate::layout_api::clamped_scroll(dom, context, node, left, top)
                }
                None => (left.max(0), top.max(0)),
            };
            dom.set_scroll_offset(node, left, top);
            Ok(JsValue::Undefined)
        });
    }
    {
        let layout_context = layout.clone();
        let image_context = layout.clone();
        dom_host!(runtime, slot, "__jawn_dom_computed_style", |dom, args| {
            let node = arg_id(args, 0, "node")?;
            Ok(JsValue::String(match layout_context.as_ref() {
                Some(context) => crate::layout_api::computed_style_json(dom, context, node),
                None => "{}".to_string(),
            }))
        });
        dom_host!(runtime, slot, "__jawn_dom_image_info", |dom, args| {
            let node = arg_id(args, 0, "node")?;
            Ok(JsValue::String(match image_context.as_ref() {
                Some(context) => crate::layout_api::image_info_json(dom, context, node),
                None => "{\"complete\":true,\"width\":0,\"height\":0}".to_string(),
            }))
        });
    }
    {
        let layout_context = layout.clone();
        dom_host!(runtime, slot, "__jawn_dom_elements_from_point", |dom, args| {
            let x = arg_point(args, 0);
            let y = arg_point(args, 1);
            Ok(JsValue::String(match layout_context.as_ref() {
                Some(context) => {
                    crate::layout_api::elements_from_point_json(dom, context, x, y)
                }
                None => "[]".to_string(),
            }))
        });
    }
    {
        let layout_context = layout.clone();
        dom_host!(runtime, slot, "__jawn_match_media", |_dom, args| {
            let query = arg_str(args, 0, "media query")?;
            Ok(JsValue::String(match layout_context.as_ref() {
                Some(context) => crate::layout_api::match_media_json(context, &query),
                None => "{\"matches\":false}".to_string(),
            }))
        });
    }
    {
        let layout_context = layout.clone();
        dom_host!(runtime, slot, "__jawn_dom_viewport", |_dom, _args| {
            Ok(JsValue::String(match layout_context.as_ref() {
                Some(context) => crate::layout_api::viewport_json(context),
                None => "{\"width\":0,\"height\":0}".to_string(),
            }))
        });
    }

    runtime.eval(DOM_SHIM_JS)?;
    runtime.drain_jobs()?;
    let jquery_allowed = match jquery_policy {
        Some(policy) => policy.allows_origin(url),
        None => true,
    };
    if jquery_allowed {
        jquery::install_jquery_bindings(runtime, &slot, jquery_policy)?;
    }
    Ok(DomBindingGuard { slot })
}

/// Forward one DOM event to the JS shim listeners (`__jawn_dom_dispatch_js`)
/// without re-dispatching it through the Rust listener store. Used by the
/// engine-side event bridge after a `Dom` action already dispatched the event.
pub fn forward_event_to_js(
    runtime: &mut dyn JsRuntime,
    target: NodeId,
    event: &Event,
) -> Result<(), String> {
    let modifiers = (event.modifiers.shift as u8)
        | ((event.modifiers.ctrl as u8) << 1)
        | ((event.modifiers.alt as u8) << 2)
        | ((event.modifiers.meta as u8) << 3);
    let optional_string = |value: &Option<String>| {
        value
            .clone()
            .map(JsValue::String)
            .unwrap_or(JsValue::Undefined)
    };
    let optional_number = |value: Option<u32>| {
        value
            .map(|number| JsValue::Number(number as f64))
            .unwrap_or(JsValue::Undefined)
    };
    let args = [
        JsValue::Number(target as f64),
        JsValue::String(event.kind.clone()),
        JsValue::Bool(event.bubbles),
        JsValue::Bool(event.cancelable),
        optional_string(&event.detail),
        optional_string(&event.key),
        JsValue::Number(modifiers as f64),
        optional_string(&event.input_type),
        optional_string(&event.data),
        JsValue::Number(event.button as f64),
        JsValue::Number(event.buttons as f64),
        JsValue::Number(event.client_x as f64),
        JsValue::Number(event.client_y as f64),
        JsValue::Number(event.screen_x as f64),
        JsValue::Number(event.screen_y as f64),
        JsValue::Number(event.delta_x as f64),
        JsValue::Number(event.delta_y as f64),
        optional_number(event.pointer_id),
        optional_string(&event.pointer_type),
        event
            .is_primary
            .map(JsValue::Bool)
            .unwrap_or(JsValue::Undefined),
        event
            .related_target
            .map(|node| JsValue::Number(node as f64))
            .unwrap_or(JsValue::Undefined),
        event
            .submitter
            .map(|node| JsValue::Number(node as f64))
            .unwrap_or(JsValue::Undefined),
        JsValue::Number(event.time_stamp),
        JsValue::Bool(event.is_trusted),
    ];
    let outcome = crate::containment::contain("dispatch", || {
        runtime.call_global("__jawn_dom_dispatch_js", &args)?;
        runtime.drain_jobs()
    });
    match outcome {
        Ok(Ok(())) => Ok(()),
        Ok(Err(error)) => Err(error.message),
        Err(message) => Err(message),
    }
}

impl Page {
    /// Run a DOM action that dispatches events (focus, key, click) and forward
    /// every event it dispatched to the JS listeners, exactly once and in
    /// dispatch order. The Rust listener store has already seen each event.
    pub fn forward_dom_events_to_js<R>(
        &mut self,
        runtime: &mut dyn JsRuntime,
        action: impl FnOnce(&mut Dom) -> R,
    ) -> R {
        let slot = self.dom_slot.clone();
        let _link = slot.as_ref().map(|slot| slot.link(&mut self.dom));
        self.dom.begin_event_trace();
        let result = action(&mut self.dom);
        let events = self.dom.take_event_trace();
        for (target, event) in events {
            if let Err(message) = forward_event_to_js(runtime, target, &event) {
                self.crashes.record("dispatch", message);
            }
        }
        result
    }

    /// Forward one DOM event that a `Dom` action already dispatched to the JS
    /// shim listeners, linking the DOM slot so the shim's DOM host calls work.
    pub fn forward_dispatched_event_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        target: NodeId,
        event: &Event,
    ) {
        let slot = self.dom_slot.clone();
        let _link = slot.as_ref().map(|slot| slot.link(&mut self.dom));
        if let Err(message) = forward_event_to_js(runtime, target, event) {
            self.crashes.record("dispatch", message);
        }
    }

    /// Focus a node from the engine side and forward the resulting
    /// blur/focusout/focus/focusin events to JS listeners.
    pub fn focus_node(&mut self, runtime: &mut dyn JsRuntime, node: NodeId) -> bool {
        self.forward_dom_events_to_js(runtime, |dom| dom.focus(node))
    }

    /// Clear engine focus and forward blur/focusout to JS listeners.
    pub fn blur_active(&mut self, runtime: &mut dyn JsRuntime) -> bool {
        self.forward_dom_events_to_js(runtime, |dom| dom.blur())
    }

    /// Tab order focus from the engine side, forwarding focus events.
    pub fn tab_focus_next(&mut self, runtime: &mut dyn JsRuntime) -> Option<NodeId> {
        self.forward_dom_events_to_js(runtime, |dom| dom.focus_next())
    }

    pub fn tab_focus_previous(&mut self, runtime: &mut dyn JsRuntime) -> Option<NodeId> {
        self.forward_dom_events_to_js(runtime, |dom| dom.focus_previous())
    }

    /// Dispatch a keydown from the engine side and forward its default-action
    /// events (beforeinput/input/change/focus moves) to JS listeners.
    pub fn key_down_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        key: &str,
        modifiers: Modifiers,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| dom.key_down(node, key, modifiers))
    }

    pub fn key_up_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        key: &str,
        modifiers: Modifiers,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| dom.key_up(node, key, modifiers))
    }

    /// Dispatch a click from the engine side (form/link defaults included)
    /// and forward its events to JS listeners.
    pub fn click_to_js(&mut self, runtime: &mut dyn JsRuntime, node: NodeId) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| dom.click(node))
    }

    /// Dispatch a `pointerdown` from the engine (compositor/Android) and
    /// forward it to JS listeners.
    pub fn pointer_down_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
        client_x: i32,
        client_y: i32,
        button: i16,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| {
            dom.pointer_down(
                node,
                pointer_id,
                pointer_type,
                primary,
                client_x,
                client_y,
                button,
            )
        })
    }

    /// Dispatch a `pointermove` from the engine and forward it to JS listeners.
    pub fn pointer_move_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
        client_x: i32,
        client_y: i32,
        buttons: u16,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| {
            dom.pointer_move(
                node,
                pointer_id,
                pointer_type,
                primary,
                client_x,
                client_y,
                buttons,
            )
        })
    }

    /// Dispatch a `pointerup` from the engine and forward it to JS listeners.
    pub fn pointer_up_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
        client_x: i32,
        client_y: i32,
        button: i16,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| {
            dom.pointer_up(
                node,
                pointer_id,
                pointer_type,
                primary,
                client_x,
                client_y,
                button,
            )
        })
    }

    /// Dispatch a `pointercancel` from the engine and forward it to JS.
    pub fn pointer_cancel_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        pointer_id: u32,
        pointer_type: &str,
        primary: bool,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| {
            dom.pointer_cancel(
                node,
                pointer_id,
                pointer_type,
                primary,
                client_x,
                client_y,
            )
        })
    }

    /// Dispatch a `touchstart` from the engine and forward it to JS listeners.
    pub fn touch_start_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        pointer_id: u32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| {
            dom.touch_start(node, pointer_id, client_x, client_y)
        })
    }

    /// Dispatch a `touchmove` from the engine and forward it to JS listeners.
    pub fn touch_move_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        pointer_id: u32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| {
            dom.touch_move(node, pointer_id, client_x, client_y)
        })
    }

    /// Dispatch a `touchend` from the engine and forward it to JS listeners.
    pub fn touch_end_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        pointer_id: u32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| {
            dom.touch_end(node, pointer_id, client_x, client_y)
        })
    }

    /// Dispatch a `touchcancel` from the engine and forward it to JS listeners.
    pub fn touch_cancel_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        pointer_id: u32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| {
            dom.touch_cancel(node, pointer_id, client_x, client_y)
        })
    }

    /// Dispatch a `wheel` event from the engine and forward it to JS.
    pub fn wheel_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        delta_x: i32,
        delta_y: i32,
        client_x: i32,
        client_y: i32,
    ) -> Event {
        self.forward_dom_events_to_js(runtime, |dom| {
            dom.wheel(node, delta_x, delta_y, client_x, client_y)
        })
    }

    /// Begin an IME composition from the engine and forward its events to JS.
    pub fn composition_start_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
    ) -> bool {
        self.forward_dom_events_to_js(runtime, |dom| dom.composition_start(node))
    }

    /// Update the IME preedit text and forward its events to JS.
    pub fn composition_update_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        text: &str,
    ) -> bool {
        self.forward_dom_events_to_js(runtime, |dom| dom.composition_update(node, text))
    }

    /// Commit the IME composition and forward `compositionend`/`input` to JS.
    pub fn composition_commit_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        text: &str,
    ) -> bool {
        self.forward_dom_events_to_js(runtime, |dom| dom.composition_commit(node, text))
    }

    /// Cancel the IME composition and forward `compositionend` to JS.
    pub fn composition_cancel_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
    ) -> bool {
        self.forward_dom_events_to_js(runtime, |dom| dom.composition_cancel(node))
    }

    /// Insert engine IME/key text and forward the `beforeinput`/`input`
    /// events to JS listeners.
    pub fn insert_text_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
        text: &str,
    ) -> bool {
        self.forward_dom_events_to_js(runtime, |dom| dom.insert_text(node, text))
    }

    /// Delete backward from the engine IME/key and forward its input events.
    pub fn delete_backward_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
    ) -> bool {
        self.forward_dom_events_to_js(runtime, |dom| dom.delete_backward(node))
    }

    /// Delete forward from the engine IME/key and forward its input events.
    pub fn delete_forward_to_js(
        &mut self,
        runtime: &mut dyn JsRuntime,
        node: NodeId,
    ) -> bool {
        self.forward_dom_events_to_js(runtime, |dom| dom.delete_forward(node))
    }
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

    #[test]
    fn insertion_apis_and_fragments_drive_the_live_dom() {
        let mut dom = Dom::parse("<div id=\"p\"><span id=\"a\">x</span></div>");
        let mut runtime = RecordingRuntime::new();
        let guard = install_dom_host_functions(&mut dom, "https://example.test/", &mut runtime)
            .unwrap();
        let shim = runtime.evals[0].clone();
        assert!(shim.contains("insertAdjacentHTML"));
        assert!(shim.contains("createDocumentFragment"));
        assert!(shim.contains("createElementNS"));
        assert!(shim.contains("replaceWith"));
        assert!(shim.contains("replaceChild"));
        let p = dom.get_element_by_id("p").unwrap();
        runtime
            .call_global(
                "__jawn_dom_insert_adjacent_html",
                &[
                    (p as f64).into(),
                    "beforeend".into(),
                    "<b id=\"end\">e</b>".into(),
                ],
            )
            .unwrap();
        let a = dom.get_element_by_id("a").unwrap();
        runtime
            .call_global(
                "__jawn_dom_insert_adjacent_html",
                &[(a as f64).into(), "beforebegin".into(), "mid".into()],
            )
            .unwrap();
        assert_eq!(
            dom.inner_html(p),
            "mid<span id=\"a\">x</span><b id=\"end\">e</b>"
        );
        let end = dom.get_element_by_id("end").unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_dom_next_sibling", &[(a as f64).into()])
                .unwrap(),
            JsValue::Number(end as f64)
        );
        let error = runtime
            .call_global(
                "__jawn_dom_insert_adjacent_html",
                &[(p as f64).into(), "sideways".into(), "<i></i>".into()],
            )
            .unwrap_err();
        assert!(error.message.contains("insertion position"), "{}", error.message);
        drop(guard);
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn jawnjs_replace_child_swaps_in_a_fragment() {
        use crate::Page;

        let mut page = Page::parse(
            "<div id=\"p\"><span id=\"old\">old</span></div>\
             <script>\
               var p = document.getElementById('p');\
               var old = document.getElementById('old');\
               var frag = document.createDocumentFragment();\
               var b = document.createElement('b');\
               b.id = 'new_b'; b.textContent = 'one';\
               var c = document.createElement('i');\
               c.id = 'new_c'; c.textContent = 'two';\
               frag.appendChild(b);\
               frag.appendChild(c);\
               var returned = p.replaceChild(frag, old);\
               globalThis.returnedOld = (returned === old);\
               globalThis.fragmentChildren = frag.childNodes.length;\
             </script>",
        );
        let mut runtime = crate::select_runtime(Some("jawnjs")).expect("jawnjs runtime");
        page.run_scripts_for_url_with_dom("https://jawnos.test/manager", &mut *runtime)
            .unwrap();
        let p = page.dom.get_element_by_id("p").unwrap();
        assert_eq!(
            page.dom.inner_html(p),
            "<b id=\"new_b\">one</b><i id=\"new_c\">two</i>"
        );
        assert_eq!(runtime.eval("returnedOld").unwrap(), crate::runtime::JsValue::Bool(true));
        assert_eq!(runtime.eval("fragmentChildren").unwrap(), crate::runtime::JsValue::Number(0.0));
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn jawnjs_renders_route_data_into_the_page() {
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
        let mut runtime = crate::JawnJsRuntime::new().expect("jawnjs runtime");
        crate::RouteBridge::new(ClockRoute)
            .install(&mut runtime)
            .expect("route bridge installs on jawnjs");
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

    #[cfg(feature = "jawnjs")]
    #[test]
    fn removed_dom_nodes_drop_cached_wrappers_and_listeners() {
        use crate::Page;

        let mut page = Page::parse(
            r#"<div id="root"></div><script>
                window.buildAndClear = function (n) {
                  var root = document.getElementById('root');
                  for (var i = 0; i < n; i++) {
                    var d = document.createElement('div');
                    var s = document.createElement('span');
                    s.textContent = 'row ' + i;
                    s.addEventListener('click', function () {});
                    d.appendChild(s);
                    root.appendChild(d);
                    d.remove();
                  }
                };
            </script>"#,
        );
        let mut runtime = crate::JawnJsRuntime::new().expect("jawnjs runtime");
        // Keep the DOM binding guard/slot alive across the post-load mutation and
        // GC evals below: `run_page`/`run_scripts_in_dom` drop the turn guard on
        // return, clearing the shared DomSlot so later __jawn_dom_* host calls
        // reject with "DOM binding scope ended". This retention loop drives
        // repeated removeChild -> GC turns in one live in-process session, so
        // install the bindings once, hold the guard, and run the page script plus
        // later evals against it (job 00000764 / slice 00000740).
        let _guard = install_dom_host_functions(
            &mut page.dom,
            "https://example.test/page",
            &mut runtime,
        )
        .expect("install dom host functions");
        page.run_scripts(&mut runtime)
            .expect("page scripts define buildAndClear");
        runtime.eval("window.buildAndClear(50)").unwrap();
        runtime.collect_garbage();
        let baseline = runtime.heap_stats().0;
        runtime.eval("window.buildAndClear(400)").unwrap();
        runtime.collect_garbage();
        let after = runtime.heap_stats().0;
        assert!(
            after <= baseline + 5_000,
            "removed nodes must not retain DOM wrappers/listeners: baseline={baseline} after={after}"
        );
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn wrapping_dom_nodes_allocates_constant_heap_objects_per_node() {
        use crate::Page;

        // Job 00001049: the DOM wrapper object literal re-created ~180
        // accessor/method functions per wrapped node, so the Manager's ~13k DOM
        // nodes cost ~2M jawnjs heap objects and tripped the 2,000,000 cap. The
        // shared functions now live on nodeProto (reading this._id); a wrapper
        // is one plain object.
        let mut page = Page::parse(
            r#"<div id="host"></div><script>
                window.wrapRows = function (n) {
                  var host = document.getElementById('host');
                  for (var i = 0; i < n; i++) {
                    var d = document.createElement('div');
                    d.id = 'r' + i;
                    d.className = 'row';
                    d.setAttribute('data-i', String(i));
                    var s = document.createElement('span');
                    s.textContent = 'row ' + i;
                    d.appendChild(s);
                    host.appendChild(d);
                    globalThis.__touch = d.tagName + d.nodeType + s.textContent +
                      d.getAttribute('data-i');
                  }
                };
            </script>"#,
        );
        let mut runtime = crate::JawnJsRuntime::new().expect("jawnjs runtime");
        let _guard = install_dom_host_functions(
            &mut page.dom,
            "https://example.test/page",
            &mut runtime,
        )
        .expect("install dom host functions");
        page.run_scripts(&mut runtime)
            .expect("page scripts define wrapRows");
        runtime.collect_garbage();
        let baseline = runtime.heap_stats().0;
        runtime.eval("window.wrapRows(400)").unwrap();
        runtime.collect_garbage();
        let after = runtime.heap_stats().0;
        let delta = after.saturating_sub(baseline);
        // 400 div + span pairs = 800 live wrappers: one object each. The old
        // per-node literal cost ~180 objects per wrapper (~144k for this run).
        assert!(
            delta >= 400,
            "wrapped nodes must stay live on the heap: baseline={baseline} after={after}"
        );
        assert!(
            delta <= 400 * 2 * 4,
            "wrapping 400 nodes allocated {delta} heap objects (baseline={baseline} after={after}); \
             the DOM wrapper is re-creating its functions per node"
        );
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn remove_child_detach_retains_wrapper_identity_and_listeners() {
        use crate::Page;

        // Native removeChild is the jQuery .detach()/move primitive: it detaches
        // and returns the child but must NOT drop the cached wrapper, JS listeners
        // or jQuery event/data, so the node can be re-attached with identity and
        // handlers intact (job 00000764, decision A; compositor-backed-engine.md
        // "Resolved 2026-12-29 (00000740/00000764)"). Permanent discard goes through
        // remove()/replaceChildren()/innerHTML or jQuery .empty()/.remove(), which
        // clean via forgetSubtree + cleanNodeEvents/__jawn_dom_forget_node.
        let mut page = Page::parse(
            r#"<div id="dhost"></div><script>
                window.detachSetup = function () {
                  var host = document.getElementById('dhost');
                  var p = document.createElement('div');
                  var c = document.createElement('span');
                  c.textContent = 'detach me';
                  var clicks = 0;
                  c.addEventListener('click', function () { clicks++; });
                  p.appendChild(c);
                  host.appendChild(p);
                  window.__d = { host: host, p: p, c: c, clicks: function () { return clicks; } };
                };
                window.detachRun = function () {
                  var d = window.__d;
                  var before = d.clicks();
                  var ret = d.p.removeChild(d.c);
                  var sameReturn = (ret === d.c);
                  var sameWrapper = (typeof __jawn_wrap === 'function')
                    ? (__jawn_wrap(d.c._id) === d.c) : true;
                  d.c.dispatchEvent(new Event('click', { bubbles: false }));
                  var afterDetach = d.clicks();
                  var listenerKept = (afterDetach === before + 1);
                  d.p.appendChild(d.c);
                  d.c.dispatchEvent(new Event('click', { bubbles: false }));
                  var afterReattach = d.clicks();
                  var reattachFired = (afterReattach === afterDetach + 1);
                  var reattached = (d.c.parentNode === d.p);
                  window.__detachResult = {
                    sameReturn: sameReturn,
                    sameWrapper: sameWrapper,
                    listenerKept: listenerKept,
                    reattachFired: reattachFired,
                    reattached: reattached
                  };
                };
            </script>"#,
        );
        let mut runtime = crate::JawnJsRuntime::new().expect("jawnjs runtime");
        let _guard = install_dom_host_functions(
            &mut page.dom,
            "https://example.test/detach",
            &mut runtime,
        )
        .expect("install dom host functions");
        page.run_scripts(&mut runtime)
            .expect("page scripts define detach helpers");
        runtime.eval("window.detachSetup()").unwrap();
        runtime.eval("window.detachRun()").unwrap();
        for field in ["sameReturn", "sameWrapper", "listenerKept", "reattachFired", "reattached"] {
            assert_eq!(
                runtime.eval(&format!("window.__detachResult.{}", field)).unwrap(),
                JsValue::Bool(true),
                "removeChild detach must retain wrapper identity and listeners: {}",
                field
            );
        }
    }

    #[test]
    fn form_selection_ime_files_and_validity_host_functions_roundtrip() {
        let mut dom = Dom::parse(
            "<form><input id=\"a\" name=\"q\" value=\"start\">\
             <input id=\"r\" required>\
             <textarea id=\"t\">hi</textarea>\
             <select id=\"s\" multiple><option value=\"a\">A</option>\
             <option value=\"b\">B</option><option value=\"c\">C</option></select>\
             <input id=\"f\" type=\"file\"></form>",
        );
        let a = dom.get_element_by_id("a").unwrap();
        let r = dom.get_element_by_id("r").unwrap();
        let t = dom.get_element_by_id("t").unwrap();
        let s = dom.get_element_by_id("s").unwrap();
        let f = dom.get_element_by_id("f").unwrap();
        let mut runtime = RecordingRuntime::new();
        let guard =
            install_dom_host_functions(&mut dom, "https://example.test/form", &mut runtime).unwrap();
        let shim = &runtime.evals[0];
        assert!(shim.contains("selectedValues"));
        assert!(shim.contains("setSelectionRange"));
        assert!(shim.contains("globalThis.navigator"));
        assert!(shim.contains("globalThis.console"));
        assert!(shim.contains("__jawn_dom_dispatch_js"));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_environment", &[])
                .unwrap()
                .as_str()
                .unwrap()
                .contains("jawn-web"),
            true
        );

        assert_eq!(
            runtime.call_global("__jawn_dom_selection", &[(a as f64).into()]).unwrap(),
            JsValue::String("{\"start\":5,\"end\":5}".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_set_selection",
                    &[(a as f64).into(), 0.0.into(), 0.0.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_insert_text", &[(a as f64).into(), "Hi ".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.value(a).as_deref(), Some("Hi start"));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_delete_backward", &[(a as f64).into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.value(a).as_deref(), Some("Histart"));

        assert_eq!(
            runtime
                .call_global("__jawn_dom_composition_start", &[(t as f64).into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_composition_update",
                    &[(t as f64).into(), "に".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime.call_global("__jawn_dom_composition_text", &[(t as f64).into()]).unwrap(),
            JsValue::String("に".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_composition_commit",
                    &[(t as f64).into(), "に".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.value(t).as_deref(), Some("hiに"));

        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_set_selected_values",
                    &[(s as f64).into(), "a".into(), "c".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime.call_global("__jawn_dom_selected_values", &[(s as f64).into()]).unwrap(),
            JsValue::String("[\"a\",\"c\"]".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_set_files",
                    &[(f as f64).into(), "a.txt".into(), "b.txt".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime.call_global("__jawn_dom_files", &[(f as f64).into()]).unwrap(),
            JsValue::String("[\"a.txt\",\"b.txt\"]".into())
        );
        assert_eq!(
            runtime.call_global("__jawn_dom_validity", &[(r as f64).into()]).unwrap(),
            JsValue::Bool(false)
        );
        runtime
            .call_global("__jawn_dom_set_value", &[(r as f64).into(), "ok".into()])
            .unwrap();
        assert_eq!(
            runtime.call_global("__jawn_dom_validity", &[(r as f64).into()]).unwrap(),
            JsValue::Bool(true)
        );
        drop(guard);
    }

    #[test]
    fn native_event_dispatch_reaches_rust_listeners_and_js_bridge_is_installed() {
        use std::cell::RefCell;
        use std::rc::Rc;

        let mut dom = Dom::parse("<button id=\"b\">Go</button>");
        let b = dom.get_element_by_id("b").unwrap();
        let seen = Rc::new(RefCell::new(Vec::new()));
        let seen_listener = Rc::clone(&seen);
        dom.add_event_listener(b, "ping", false, move |event, _dom| {
            seen_listener
                .borrow_mut()
                .push(event.detail.clone().unwrap_or_default());
        });
        dom.add_event_listener(b, "cancel", false, |event, _dom| {
            event.prevent_default();
        });
        let mut runtime = RecordingRuntime::new();
        let guard =
            install_dom_host_functions(&mut dom, "https://example.test/page", &mut runtime).unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_dispatch_native",
                    &[(b as f64).into(), "ping".into(), true.into(), true.into(), "hello".into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(seen.borrow().as_slice(), ["hello"]);
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_dispatch_native",
                    &[(b as f64).into(), "cancel".into(), true.into(), true.into()]
                )
                .unwrap(),
            JsValue::Bool(false)
        );
        drop(guard);
    }

    #[test]
    fn native_dispatch_carries_keyboard_pointer_and_focus_fields() {
        use std::cell::RefCell;
        use std::rc::Rc;

        let mut dom = Dom::parse("<input id=\"i\"><button id=\"b\">Go</button>");
        let input = dom.get_element_by_id("i").unwrap();
        let button = dom.get_element_by_id("b").unwrap();
        let seen = Rc::new(RefCell::new(Vec::new()));
        let seen_listener = Rc::clone(&seen);
        dom.add_event_listener(button, "keydown", false, move |event, _dom| {
            seen_listener.borrow_mut().push((
                event.key.clone(),
                event.modifiers,
                event.input_type.clone(),
                event.data.clone(),
                event.button,
                event.buttons,
                (event.client_x, event.client_y),
                (event.screen_x, event.screen_y),
                (event.delta_x, event.delta_y),
                event.pointer_id,
                event.pointer_type.clone(),
                event.is_primary,
                event.related_target,
                event.submitter,
            ));
        });
        let mut runtime = RecordingRuntime::new();
        let guard =
            install_dom_host_functions(&mut dom, "https://example.test/page", &mut runtime).unwrap();
        runtime
            .call_global(
                "__jawn_dom_dispatch_native",
                &[
                    (button as f64).into(),
                    "keydown".into(),
                    true.into(),
                    true.into(),
                    "detail".into(),
                    "ArrowRight".into(),
                    9.0.into(),
                    "insertText".into(),
                    "z".into(),
                    2.0.into(),
                    5.0.into(),
                    11.0.into(),
                    22.0.into(),
                    110.0.into(),
                    220.0.into(),
                    (-3.0f64).into(),
                    7.0.into(),
                    42.0.into(),
                    "pen".into(),
                    true.into(),
                    (input as f64).into(),
                    (button as f64).into(),
                ],
            )
            .unwrap();
        let seen = seen.borrow();
        assert_eq!(seen.len(), 1);
        let event = &seen[0];
        assert_eq!(event.0.as_deref(), Some("ArrowRight"));
        assert!(event.1.shift && !event.1.ctrl && !event.1.alt && event.1.meta);
        assert_eq!(event.2.as_deref(), Some("insertText"));
        assert_eq!(event.3.as_deref(), Some("z"));
        assert_eq!(event.4, 2);
        assert_eq!(event.5, 5);
        assert_eq!(event.6, (11, 22));
        assert_eq!(event.7, (110, 220));
        assert_eq!(event.8, (-3, 7));
        assert_eq!(event.9, Some(42));
        assert_eq!(event.10.as_deref(), Some("pen"));
        assert_eq!(event.11, Some(true));
        assert_eq!(event.12, Some(input));
        assert_eq!(event.13, Some(button));
        drop(guard);
    }

    #[test]
    fn host_boundary_rejects_oversized_and_nul_strings_and_logs_console() {
        let mut dom = Dom::parse("<div id=\"x\"></div>");
        let x = dom.get_element_by_id("x").unwrap();
        let mut runtime = RecordingRuntime::new();
        let guard =
            install_dom_host_functions(&mut dom, "https://example.test/page", &mut runtime).unwrap();
        let huge = "x".repeat(MAX_BINDING_STRING_BYTES + 1);
        let error = runtime
            .call_global(
                "__jawn_dom_set_attr",
                &[
                    (x as f64).into(),
                    "title".into(),
                    JsValue::String(huge),
                ],
            )
            .unwrap_err();
        assert!(error.message.contains("exceeds"), "{}", error.message);
        let error = runtime
            .call_global(
                "__jawn_dom_set_attr",
                &[(x as f64).into(), "title".into(), "bad\0name".into()],
            )
            .unwrap_err();
        assert!(error.message.contains("NUL"), "{}", error.message);
        assert_eq!(
            runtime
                .call_global("__jawn_console", &["log".into(), "hello".into()])
                .unwrap(),
            JsValue::Undefined
        );
        assert!(runtime
            .call_global("__jawn_console", &["bogus".into(), "hello".into()])
            .is_err());
        drop(guard);
    }

    #[test]
    fn dom_host_functions_refuse_reentrant_calls_past_the_depth_cap() {
        let mut dom = Dom::parse("<div id=\"x\"></div>");
        let x = dom.get_element_by_id("x").unwrap();
        let mut runtime = RecordingRuntime::new();
        let guard =
            install_dom_host_functions(&mut dom, "https://example.test/page", &mut runtime).unwrap();
        let mut held = Vec::new();
        for _ in 0..crate::hardening::MAX_HOST_REENTRANCY_DEPTH {
            held.push(crate::hardening::ReentrancyGuard::enter().unwrap());
        }
        let error = runtime
            .call_global(
                "__jawn_dom_set_attr",
                &[(x as f64).into(), "title".into(), "ok".into()],
            )
            .unwrap_err();
        assert!(
            error.message.contains("re-entrancy"),
            "{}",
            error.message
        );
        assert!(runtime
            .call_global(
                "__jawn_dom_set_attr",
                &[(x as f64).into(), "title".into(), "still-refused".into()],
            )
            .is_err());
        drop(held);
        runtime
            .call_global(
                "__jawn_dom_set_attr",
                &[(x as f64).into(), "title".into(), "ok".into()],
            )
            .unwrap();
        assert_eq!(dom.attr(x, "title"), Some("ok"));
        drop(guard);
    }

    #[test]
    fn inline_handler_policy_and_attribute_lookup_follow_the_install_flag() {
        let mut dom = Dom::parse("<button id=\"b\" onclick=\"go()\">Go</button>");
        let b = dom.get_element_by_id("b").unwrap();
        let mut runtime = RecordingRuntime::new();
        let guard = install_dom_host_functions_with_policy(
            &mut dom,
            "https://example.test/page",
            &mut runtime,
            true,
        )
        .unwrap();
        assert!(runtime.evals[0].contains("invokeInline"));
        assert!(runtime.evals[0].contains("__jawn_dom_inline_handlers_allowed"));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_inline_handlers_allowed", &[])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_inline_handler", &[(b as f64).into(), "click".into()])
                .unwrap(),
            JsValue::String("go()".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_inline_handler", &[(b as f64).into(), "change".into()])
                .unwrap(),
            JsValue::Null
        );
        drop(guard);

        let mut dom = Dom::parse("<button onclick=\"go()\">Go</button>");
        let mut runtime = RecordingRuntime::new();
        let _guard =
            install_dom_host_functions(&mut dom, "https://example.test/page", &mut runtime).unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_dom_inline_handlers_allowed", &[])
                .unwrap(),
            JsValue::Bool(false)
        );
    }

    #[test]
    fn engine_focus_key_and_click_events_reach_js_listeners_once() {
        use std::sync::{Arc, Mutex};

        let calls: Arc<Mutex<Vec<Vec<JsValue>>>> = Arc::new(Mutex::new(Vec::new()));
        let recorded = Arc::clone(&calls);
        let mut runtime = RecordingRuntime::new();
        runtime
            .define_host_function(
                "__jawn_dom_dispatch_js",
                Box::new(move |args| {
                    recorded.lock().unwrap().push(args.to_vec());
                    Ok(JsValue::Undefined)
                }),
            )
            .unwrap();

        let mut page = Page::parse(
            "<input id=\"name\"><button id=\"go\">Go</button>",
        );
        let input = page.dom.get_element_by_id("name").unwrap();
        let button = page.dom.get_element_by_id("go").unwrap();
        let native_focus = Arc::new(Mutex::new(0usize));
        let native_counter = Arc::clone(&native_focus);
        page.dom.add_event_listener(input, "focus", false, move |_event, _dom| {
            *native_counter.lock().unwrap() += 1;
        });

        assert!(page.focus_node(&mut runtime, input));
        let kinds = |calls: &Arc<Mutex<Vec<Vec<JsValue>>>>| -> Vec<String> {
            calls
                .lock()
                .unwrap()
                .iter()
                .map(|args| match args.get(1) {
                    Some(JsValue::String(kind)) => kind.clone(),
                    _ => String::new(),
                })
                .collect()
        };
        assert_eq!(*native_focus.lock().unwrap(), 1, "native listener sees one focus");
        assert_eq!(
            kinds(&calls),
            vec!["focus".to_string(), "focusin".to_string()],
            "JS listeners see focus then focusin once"
        );

        calls.lock().unwrap().clear();
        page.key_down_to_js(&mut runtime, input, "a", Modifiers::default());
        let key_kinds = kinds(&calls);
        assert!(key_kinds.contains(&"keydown".to_string()), "{key_kinds:?}");
        assert!(key_kinds.contains(&"beforeinput".to_string()), "{key_kinds:?}");
        assert!(key_kinds.contains(&"input".to_string()), "{key_kinds:?}");

        calls.lock().unwrap().clear();
        assert!(page.tab_focus_next(&mut runtime).is_some());
        let tab_kinds = kinds(&calls);
        assert!(tab_kinds.contains(&"blur".to_string()), "{tab_kinds:?}");
        assert!(tab_kinds.contains(&"focus".to_string()), "{tab_kinds:?}");

        calls.lock().unwrap().clear();
        page.click_to_js(&mut runtime, button);
        assert!(kinds(&calls).contains(&"click".to_string()));

        calls.lock().unwrap().clear();
        assert!(page.blur_active(&mut runtime));
        assert!(kinds(&calls).contains(&"blur".to_string()));
    }

    #[test]
    fn scroll_host_functions_update_and_clamp_the_dom() {
        let mut dom = Dom::parse("<div id=\"sc\"><div id=\"big\"></div></div>");
        let sheet = crate::css::StyleSheet::parse(
            "#sc { width: 10px; height: 8px; overflow: hidden; } \
             #big { width: 30px; height: 20px; }",
        );
        let layout = LayoutBindings::new(
            std::sync::Arc::new(std::sync::Mutex::new(sheet)),
            std::sync::Arc::new(std::sync::Mutex::new((40, 40))),
            std::sync::Arc::new(std::sync::atomic::AtomicU64::new(0)),
        );
        let mut runtime = RecordingRuntime::new();
        let guard = install_dom_host_functions_with_policy_and_console(
            &mut dom,
            "https://example.test/scroll",
            &mut runtime,
            false,
            None,
            Some(layout),
            None,
        )
        .unwrap();
        let shim = &runtime.evals[0];
        assert!(shim.contains("get scrollLeft()"));
        assert!(shim.contains("get scrollTop()"));
        assert!(shim.contains("get scrollWidth()"));
        assert!(shim.contains("scrollTo: function"));
        assert!(shim.contains("scrollBy: function"));
        let sc = dom.get_element_by_id("sc").unwrap();
        runtime
            .call_global(
                "__jawn_dom_set_scroll",
                &[(sc as f64).into(), 999.0.into(), 4.0.into()],
            )
            .unwrap();
        assert_eq!(dom.scroll_offset(sc), (20, 4), "clamped to the extent");
        assert_eq!(
            runtime
                .call_global("__jawn_dom_scroll", &[(sc as f64).into()])
                .unwrap(),
            JsValue::String("{\"left\":20,\"top\":4}".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_scroll_metrics", &[(sc as f64).into()])
                .unwrap(),
            JsValue::String("{\"width\":30,\"height\":20}".into())
        );
        drop(guard);
    }

    #[test]
    fn form_validation_submission_and_document_window_host_functions() {
        let mut dom = Dom::parse(
            "<form id=\"f\" action=\"/go\"><input id=\"q\" name=\"q\" required>\
             <input id=\"n\" name=\"n\" type=\"number\" min=\"1\" max=\"5\" value=\"9\"></form>",
        );
        let mut runtime = RecordingRuntime::new();
        let guard =
            install_dom_host_functions(&mut dom, "https://example.test/form", &mut runtime).unwrap();
        let f = dom.get_element_by_id("f").unwrap();
        let q = dom.get_element_by_id("q").unwrap();
        let n = dom.get_element_by_id("n").unwrap();

        let json = runtime
            .call_global("__jawn_dom_validity_json", &[(q as f64).into()])
            .unwrap();
        let JsValue::String(json) = json else { panic!("validity json") };
        assert!(json.contains("\"valid\":false"), "{json}");
        assert!(json.contains("\"valueMissing\":true"), "{json}");
        let json = runtime
            .call_global("__jawn_dom_validity_json", &[(n as f64).into()])
            .unwrap();
        let JsValue::String(json) = json else { panic!("validity json") };
        assert!(json.contains("\"rangeOverflow\":true"), "{json}");

        assert!(runtime
            .call_global("__jawn_dom_validation_message", &[(q as f64).into()])
            .unwrap()
            .as_str()
            .unwrap()
            .contains("fill out"));
        runtime
            .call_global(
                "__jawn_dom_set_custom_validity",
                &[(q as f64).into(), "custom complaint".into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_dom_validation_message", &[(q as f64).into()])
                .unwrap(),
            JsValue::String("custom complaint".into())
        );

        assert_eq!(
            runtime
                .call_global("__jawn_dom_check_validity", &[(q as f64).into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_report_validity", &[(f as f64).into()])
                .unwrap(),
            JsValue::Bool(false)
        );

        // Script submit skips constraints; requestSubmit refuses them.
        assert_eq!(
            runtime
                .call_global("__jawn_dom_form_submit", &[(f as f64).into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_form_request_submit", &[(f as f64).into()])
                .unwrap(),
            JsValue::Bool(false)
        );
        runtime
            .call_global(
                "__jawn_dom_set_custom_validity",
                &[(q as f64).into(), "".into()],
            )
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_dom_form_request_submit", &[(f as f64).into()])
                .unwrap(),
            JsValue::Bool(false),
            "the overflowing number input still fails"
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_form_reset", &[(f as f64).into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_visible", &[])
                .unwrap(),
            JsValue::Bool(true)
        );
        let shim = &runtime.evals[0];
        for needle in [
            "document, 'readyState'",
            "document, 'visibilityState'",
            "document, 'hidden'",
            "document, 'cookie'",
            "document, 'defaultView'",
            "globalThis.addEventListener",
            "pageXOffset",
            "globalThis.screen",
            "devicePixelRatio",
            "reportValidity",
            "setCustomValidity",
            "requestSubmit",
        ] {
            assert!(shim.contains(needle), "shim missing {needle}");
        }
        drop(guard);
    }

    #[test]
    fn document_selection_host_functions_roundtrip() {
        let mut dom = Dom::parse("<div id=\"a\">Hello <b id=\"b\">big</b> world</div>");
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let text_a = dom.children(a)[0];
        let text_b = dom.children(b)[0];
        let mut runtime = RecordingRuntime::new();
        let guard = install_dom_host_functions(
            &mut dom,
            "https://example.test/selection",
            &mut runtime,
        )
        .unwrap();
        let shim = &runtime.evals[0];
        assert!(shim.contains("globalThis.getSelection"));
        assert!(shim.contains("selectionchange") || shim.contains("selectAllChildren"));
        assert!(shim.contains("__jawn_selection_state"));

        assert_eq!(
            runtime
                .call_global(
                    "__jawn_selection_set",
                    &[
                        (text_a as f64).into(),
                        2.0.into(),
                        (text_b as f64).into(),
                        2.0.into(),
                    ]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        let state = runtime
            .call_global("__jawn_selection_state", &[])
            .unwrap();
        let state = state.as_str().unwrap();
        assert!(state.contains("\"anchorNode\":"), "{state}");
        assert!(state.contains("\"collapsed\":false"), "{state}");
        assert!(state.contains("\"text\":\"llo bi\""), "{state}");
        assert_eq!(dom.selection_text(), "llo bi");

        assert_eq!(
            runtime
                .call_global("__jawn_selection_collapse", &[(text_a as f64).into(), 5.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(dom.document_selection().is_collapsed());
        assert_eq!(
            runtime
                .call_global("__jawn_selection_extend", &[(text_b as f64).into(), 1.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.selection_text(), " b");
        assert_eq!(
            runtime
                .call_global("__jawn_selection_select_children", &[(a as f64).into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.selection_text(), "Hello big world");
        assert_eq!(
            runtime
                .call_global("__jawn_selection_clear", &[])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(dom.document_selection().is_collapsed());
        drop(guard);
    }

    #[test]
    fn mutation_observer_form_data_and_editor_bindings_roundtrip() {
        let mut dom = Dom::parse(
            "<form id=\"f\"><input name=\"q\" value=\"hi\">\
             <input name=\"n\" value=\"2\"></form>\
             <div id=\"box\"></div>\
             <input id=\"t\" value=\"hello\">\
             <div id=\"ed\" contenteditable=\"true\">x</div>",
        );
        let f = dom.get_element_by_id("f").unwrap();
        let box_id = dom.get_element_by_id("box").unwrap();
        let t = dom.get_element_by_id("t").unwrap();
        let ed = dom.get_element_by_id("ed").unwrap();
        let mut runtime = RecordingRuntime::new();
        let guard = install_dom_host_functions(
            &mut dom,
            "https://example.test/editor",
            &mut runtime,
        )
        .unwrap();
        let shim = &runtime.evals[0];
        for needle in [
            "globalThis.MutationObserver",
            "globalThis.FormData",
            "__jawn_dom_form_entries",
            "__jawn_mo_observe",
            "setRangeText",
            "get isContentEditable",
        ] {
            assert!(shim.contains(needle), "shim missing {needle}");
        }

        let token = 7.0;
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_mo_observe",
                    &[
                        token.into(),
                        (box_id as f64).into(),
                        true.into(),
                        false.into(),
                        false.into(),
                        false.into(),
                        false.into(),
                        false.into(),
                        "".into(),
                    ]
                )
                .unwrap(),
            JsValue::Undefined
        );
        assert_eq!(dom.observer_count(), 1);
        let child = dom.create_element("p");
        dom.append_child(box_id, child).unwrap();
        let records = runtime
            .call_global("__jawn_mo_take", &[token.into()])
            .unwrap();
        let records = records.as_str().unwrap();
        assert!(records.contains("\"type\":\"childList\""), "{records}");
        assert!(records.contains(&format!("\"target\":{box_id}")), "{records}");
        assert_eq!(
            runtime
                .call_global("__jawn_mo_disconnect", &[token.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.observer_count(), 0);
        assert_eq!(
            runtime
                .call_global("__jawn_mo_take", &[token.into()])
                .unwrap(),
            JsValue::String("[]".into())
        );

        let entries = runtime
            .call_global("__jawn_dom_form_entries", &[(f as f64).into()])
            .unwrap();
        assert_eq!(
            entries,
            JsValue::String("[[\"q\",\"hi\"],[\"n\",\"2\"]]".into())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_set_range_text",
                    &[(t as f64).into(), "XY".into(), 1.0.into(), 3.0.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.value(t).as_deref(), Some("hXYlo"));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_is_contenteditable", &[(ed as f64).into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        drop(guard);
    }

    #[test]
    fn pointer_capture_host_functions_roundtrip() {
        let mut dom = Dom::parse("<div id=\"a\"></div><div id=\"b\"></div>");
        let a = dom.get_element_by_id("a").unwrap();
        let b = dom.get_element_by_id("b").unwrap();
        let mut runtime = RecordingRuntime::new();
        let guard =
            install_dom_host_functions(&mut dom, "https://example.test/pointer", &mut runtime)
                .unwrap();
        let shim = &runtime.evals[0];
        assert!(shim.contains("setPointerCapture"));
        assert!(shim.contains("releasePointerCapture"));
        assert!(shim.contains("hasPointerCapture"));
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_set_pointer_capture",
                    &[(a as f64).into(), 3.0.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_has_pointer_capture",
                    &[(a as f64).into(), 3.0.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_has_pointer_capture",
                    &[(b as f64).into(), 3.0.into()]
                )
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_release_pointer_capture",
                    &[(b as f64).into(), 3.0.into()]
                )
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_release_pointer_capture",
                    &[(a as f64).into(), 3.0.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_has_pointer_capture",
                    &[(a as f64).into(), 3.0.into()]
                )
                .unwrap(),
            JsValue::Bool(false)
        );
        drop(guard);
    }

    #[test]
    fn a2_next_five_host_functions_roundtrip() {
        let mut dom = Dom::parse(
            "<form><label id=\"l\" for=\"q\">Q</label>\
             <input id=\"q\" value=\"hi\">\
             <input id=\"n\" type=\"number\" min=\"0\" max=\"10\" step=\"5\" value=\"2\">\
             <input id=\"c\" type=\"checkbox\" checked></form>\
             <div id=\"d\">one <b>x</b> two</div>\
             <input id=\"t\" value=\"abc\">",
        );
        let l = dom.get_element_by_id("l").unwrap();
        let q = dom.get_element_by_id("q").unwrap();
        let n = dom.get_element_by_id("n").unwrap();
        let c = dom.get_element_by_id("c").unwrap();
        let d = dom.get_element_by_id("d").unwrap();
        let t = dom.get_element_by_id("t").unwrap();
        let text_d = dom.children(d)[0];
        let bold = dom.query_selector("b").unwrap();
        let bold_text = dom.children(bold)[0];
        let mut runtime = RecordingRuntime::new();
        let guard =
            install_dom_host_functions(&mut dom, "https://example.test/a2-5", &mut runtime)
                .unwrap();
        let shim = &runtime.evals[0];
        for needle in [
            "document.createRange",
            "getRangeAt",
            "addRange",
            "designMode",
            "execCommand",
            "defaultValue",
            "defaultChecked",
            "stepUp",
            "stepDown",
            "compareDocumentPosition",
            "isEqualNode",
            "nodeValue",
            "getRootNode",
            "normalize",
            "hasFocus",
            "timeStamp",
            "isTrusted",
        ] {
            assert!(shim.contains(needle), "shim missing {needle}");
        }

        assert_eq!(
            runtime
                .call_global(
                    "__jawn_range_text",
                    &[
                        (text_d as f64).into(),
                        1.0.into(),
                        (bold_text as f64).into(),
                        1.0.into(),
                    ]
                )
                .unwrap(),
            JsValue::String("ne x".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_set_design_mode", &[true.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert!(dom.design_mode());
        assert_eq!(
            runtime
                .call_global("__jawn_dom_exec_command", &[(t as f64).into(), "insertText".into(), "!".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.value(t).as_deref(), Some("abc!"));
        assert_eq!(
            runtime
                .call_global("__jawn_dom_labels", &[(q as f64).into()])
                .unwrap(),
            JsValue::String(format!("[{l}]"))
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_default_value", &[(q as f64).into()])
                .unwrap(),
            JsValue::String("hi".into())
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_default_checked", &[(c as f64).into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_dom_step_up", &[(n as f64).into(), 1.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(dom.value(n).as_deref(), Some("5"));
        assert_eq!(
            runtime.call_global("__jawn_dom_node_value", &[(text_d as f64).into()]).unwrap(),
            JsValue::String("one ".into())
        );
        let clone = dom.clone_node(bold, true).unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_is_equal_node",
                    &[(bold as f64).into(), (clone as f64).into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_dom_compare_document_position",
                    &[(d as f64).into(), (bold as f64).into()]
                )
                .unwrap(),
            JsValue::Number(20.0)
        );
        let box_id = dom.create_element("div");
        let one = dom.create_text("a");
        let two = dom.create_text("b");
        dom.append_child(box_id, one).unwrap();
        dom.append_child(box_id, two).unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_dom_normalize", &[(box_id as f64).into()])
                .unwrap(),
            JsValue::Number(1.0)
        );
        assert_eq!(dom.text_content(box_id), "ab");
        assert_eq!(
            runtime.call_global("__jawn_dom_has_focus", &[]).unwrap(),
            JsValue::Bool(true)
        );
        runtime
            .call_global("__jawn_dom_set_focus", &[false.into()])
            .unwrap();
        assert_eq!(
            runtime.call_global("__jawn_dom_has_focus", &[]).unwrap(),
            JsValue::Bool(false)
        );
        drop(guard);
    }

    #[test]
    fn dom_slot_refuses_off_thread_access_without_touching_the_pointer() {
        let mut dom = Dom::parse("<div id=\"x\">ok</div>");
        let slot = DomSlot::new(&mut dom);
        let off = slot.clone();
        let error = std::thread::spawn(move || off.with_dom(|_dom| Ok(1u8)))
            .join()
            .unwrap()
            .unwrap_err();
        assert!(error.is_named("SecurityError"), "{}", error.message);
        assert!(error.message.contains("main-thread-only"));
        assert_eq!(slot.with_dom(|_dom| Ok(2u8)).unwrap(), 2);
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn jawnjs_element_animate_samples_transform_and_opacity() {
        use crate::Page;

        let mut page = Page::parse(
            "<style>#box { width: 20px; height: 20px; background: #ff0000; }</style>\
             <div id=\"box\"></div>\
             <script>\
               var el = document.getElementById('box');\
               window.boxEl = el;\
               window.boxAnim = el.animate([\
                 { transform: 'translate(0px, 0px) scale(1, 1)', opacity: 0, offset: 0 },\
                 { transform: 'translate(10px, 0px) scale(0.5, 0.5)', opacity: 1, offset: 1 }\
               ], { duration: 100, easing: 'linear', fill: 'both' });\
               window.timing = window.boxAnim.effect.getTiming().duration;\
             </script>",
        );
        page.set_clock_fixed_ms(Some(1000));
        let mut runtime = crate::JawnJsRuntime::new().expect("jawnjs runtime");
        let policy = crate::policy::PagePolicy::untrusted();
        page.run_page("https://example.com/test", &mut runtime, &policy, 1000)
            .unwrap();
        assert_eq!(
            runtime.eval("timing").unwrap(),
            JsValue::Number(100.0),
            "effect.getTiming().duration is the animation duration"
        );
        let box_node = page.dom.get_element_by_id("box").unwrap();
        let initial_style = page.dom.attr(box_node, "style").unwrap_or("").to_string();
        assert!(
            initial_style.contains("opacity"),
            "fill both shows the first keyframe immediately: {initial_style}"
        );

        page.pump_async_at(&mut runtime, 4096, 1000).unwrap();
        assert_eq!(
            runtime.eval("boxAnim.currentTime").unwrap(),
            JsValue::Number(0.0)
        );

        page.pump_async_at(&mut runtime, 4096, 1050).unwrap();
        let style = page.dom.attr(box_node, "style").unwrap_or("").to_string();
        assert!(style.contains("translate(5px, 0px)"), "{style}");
        assert!(style.contains("scale(0.75, 0.75)"), "{style}");
        let frame = page.frame(40, 40);
        let painted = frame.pixel(15, 10);
        assert_eq!(painted.r, 255, "the animated box paints at its new rect");
        assert!(
            painted.g > 110 && painted.g < 145,
            "opacity 0.5 blends the red over white: {painted:?}"
        );
        assert_eq!(frame.pixel(2, 2), jawn_ui::Color::WHITE);

        page.pump_async_at(&mut runtime, 4096, 1100).unwrap();
        assert_eq!(
            runtime.eval("boxAnim.playState").unwrap(),
            JsValue::String("finished".into())
        );
        assert_eq!(
            runtime.eval("boxAnim.currentTime").unwrap(),
            JsValue::Number(100.0)
        );
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn jawnjs_match_media_reads_viewport_and_reduced_motion() {
        use crate::Page;

        let mut page = Page::parse(
            "<script>\
               window.mm = [\
                 matchMedia('(max-width: 600px)').matches,\
                 matchMedia('(min-width: 600px)').matches,\
                 matchMedia('(hover: hover)').matches,\
                 matchMedia('(prefers-reduced-motion: reduce)').matches\
               ].join(',');\
               setTimeout(function () {\
                 window.mmReduced = matchMedia('(prefers-reduced-motion: reduce)').matches;\
               }, 0);\
             </script>",
        );
        let mut runtime = crate::JawnJsRuntime::new().expect("jawnjs runtime");
        let policy = crate::policy::PagePolicy::untrusted();
        page.run_page("https://example.com/test", &mut runtime, &policy, 1000)
            .unwrap();
        assert_eq!(
            runtime.eval("mm").unwrap(),
            JsValue::String("true,false,true,false".into())
        );
        page.set_prefers_reduced_motion(true);
        for now in [1000, 1001, 1002, 1010] {
            page.pump_async_at(&mut runtime, 4096, now).unwrap();
        }
        assert_eq!(runtime.eval("mmReduced").unwrap(), JsValue::Bool(true));
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn jawnjs_image_element_props_and_computed_visibility_opacity() {
        use crate::Page;

        let mut page = Page::parse(
            "<style>#v { visibility: hidden; opacity: 0.5; }</style>\
             <div id=\"v\"></div>\
             <img id=\"i\" src=\"/icons/a.svg\" width=\"12\">\
             <img id=\"n\" src=\"/icons/b.svg\">\
             <script>\
               var v = document.getElementById('v');\
               var cs = getComputedStyle(v);\
               window.cssProps = [cs.visibility, cs.opacity].join(',');\
               var i = document.getElementById('i');\
               window.imgAttr = i.width + ',' + i.height + ',' + i.naturalWidth + ',' + i.complete;\
               var n = document.getElementById('n');\
               window.nEl = n;\
               window.imgNatural = n.naturalWidth + ',' + n.naturalHeight + ',' + n.complete;\
             </script>",
        );
        let mut runtime = crate::JawnJsRuntime::new().expect("jawnjs runtime");
        let policy = crate::policy::PagePolicy::untrusted();
        page.image_cache.insert(
            "/icons/b.svg",
            Some(jawn_ui::ImageData {
                width: 18,
                height: 12,
                pixels: Vec::new(),
            }),
        );
        page.run_page("https://example.com/test", &mut runtime, &policy, 1000)
            .unwrap();
        assert_eq!(
            runtime.eval("cssProps").unwrap(),
            JsValue::String("hidden,0.5".into()),
            "getComputedStyle reports visibility and opacity"
        );
        // The width attribute reflects as a number; height/naturalWidth are 0
        // until the image cache resolves the src.
        assert_eq!(
            runtime.eval("imgAttr").unwrap(),
            JsValue::String("12,0,0,false".into())
        );
        assert_eq!(
            runtime.eval("imgNatural").unwrap(),
            JsValue::String("18,12,true".into()),
            "a cached image reports its natural size and complete"
        );
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn jawnjs_sibling_getters_follow_the_dom() {
        use crate::Page;

        let mut page = Page::parse(
            "<div id=\"wrap\"><div id=\"a\"></div><span id=\"b\"></span><i id=\"c\"></i></div>\
             <script>\
               var wrap = document.getElementById('wrap');\
               var a = document.getElementById('a');\
               var b = document.getElementById('b');\
               var c = document.getElementById('c');\
               globalThis.ns = b.nextSibling && b.nextSibling.id;\
               globalThis.ps = c.previousSibling && c.previousSibling.id;\
               globalThis.nes = a.nextElementSibling && a.nextElementSibling.id;\
               globalThis.pes = c.previousElementSibling && c.previousElementSibling.id;\
               globalThis.fec = wrap.firstElementChild && wrap.firstElementChild.id;\
               globalThis.lec = wrap.lastElementChild && wrap.lastElementChild.tagName;\
               globalThis.cec = wrap.childElementCount;\
             </script>",
        );
        let mut runtime = crate::JawnJsRuntime::new().expect("jawnjs runtime");
        let policy = crate::policy::PagePolicy::untrusted();
        page.run_page("https://example.com/test", &mut runtime, &policy, 1000)
            .unwrap();
        assert_eq!(runtime.eval("ns").unwrap(), JsValue::String("c".into()));
        assert_eq!(runtime.eval("ps").unwrap(), JsValue::String("b".into()));
        assert_eq!(runtime.eval("nes").unwrap(), JsValue::String("b".into()));
        assert_eq!(runtime.eval("pes").unwrap(), JsValue::String("b".into()));
        assert_eq!(runtime.eval("fec").unwrap(), JsValue::String("a".into()));
        assert_eq!(runtime.eval("lec").unwrap(), JsValue::String("I".into()));
        assert_eq!(runtime.eval("cec").unwrap(), JsValue::Number(3.0));
    }

    #[cfg(feature = "jawnjs")]
    #[test]
    fn style_classlist_dataset_helpers_are_cached_per_node() {
        use crate::Page;

        // Job 00001049: every `el.style`, `el.classList` and `el.dataset` read
        // built a fresh helper object (and ~9 closures for classList), which
        // gave the live Music/start-menu turns a transient ~2M-object heap
        // peak even after node wrappers shared one prototype. The helpers are
        // now cached per node id and dropped with the wrapper.
        let mut page = Page::parse(
            r#"<div id="a" style="color: red; width: 10px" class="row active" data-x="v"></div><script>
                window.churn = function (n) {
                  var el = document.getElementById('a');
                  var touched = 0;
                  for (var i = 0; i < n; i++) {
                    var s = el.style;
                    var c = el.classList;
                    var ds = el.dataset;
                    touched += (s.color === 'red' ? 1 : 0) + c.length + (ds.x ? 1 : 0);
                  }
                  return touched;
                };
            </script>"#,
        );
        let mut runtime = crate::JawnJsRuntime::new().expect("jawnjs runtime");
        let _guard = install_dom_host_functions(
            &mut page.dom,
            "https://example.test/page",
            &mut runtime,
        )
        .expect("install dom host functions");
        page.run_scripts(&mut runtime)
            .expect("page scripts define churn");
        for expr in [
            "document.getElementById('a').style === document.getElementById('a').style",
            "document.getElementById('a').classList === document.getElementById('a').classList",
            "document.getElementById('a').dataset === document.getElementById('a').dataset",
        ] {
            assert_eq!(
                runtime.eval(expr).unwrap(),
                JsValue::Bool(true),
                "{expr} must return the cached helper"
            );
        }
        assert_eq!(
            runtime.eval("document.getElementById('a').style.color").unwrap(),
            JsValue::String("red".into())
        );
        assert_eq!(
            runtime.eval("document.getElementById('a').dataset.x").unwrap(),
            JsValue::String("v".into())
        );
        runtime.collect_garbage();
        let base = runtime.heap_stats().0;
        assert_eq!(
            runtime.eval("window.churn(500)").unwrap(),
            JsValue::Number(2000.0),
            "churn reads the cached style/classList/dataset values"
        );
        let after = runtime.heap_stats().0;
        assert!(
            after.saturating_sub(base) <= 500,
            "repeated helper reads must not allocate per access: base={base} after={after}"
        );
    }
}
