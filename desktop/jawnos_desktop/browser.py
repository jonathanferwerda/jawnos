"""``jawnos-browse`` -- the JawnOS Internet app's native browser window.

The Internet app has two halves. **Web** is the manager's saved-page and
measure pipeline. **Browse** is a real browser, and a live page cannot run
inside the manager's own WebView: it would share the manager's cookie jar and
its script bridge. So Browse is a sibling process with a Qt WebEngine
(Chromium) view of its own, a named on-disk profile of its own, and no app-key
bridge back into the manager.

What this window does:

* tabs, an address bar that also searches a phrase, back/forward/reload/stop,
  home, find-in-page, downloads, error pages and external protocol
  delegation;
* one persistent ``QWebEngineProfile("jawnos-browse")`` for the process under
  ``~/.config/jawnos/browse-webengine`` -- never the manager view's profile
  (``jawnos``) and never WebKitGTK's store. It is created once, kept for the
  life of the application, and shared by every page: a page must never outlive
  its profile;
* a local JSONL history;
* site-time accounting: the focused tab's registrable domain is queued as a
  ``usage_sessions`` row (``kind=site``, ``source=browser``) while this window
  is active. Spans are posted through the desktop app's stored ticket by
  :class:`jawnos_desktop.usage.ManagerClient`, which this module subclasses
  without changing;
* an ad blocker: a small baseline of ad-serving hosts enforced by a
  ``QWebEngineUrlRequestInterceptor`` plus cosmetic selectors injected into an
  isolated script world, and bug mode -- a picker that hides the element a
  person taps and remembers that selector for the site in ``adblock.json``;
* ``--mode measure``: a message-only element picker that posts the clicked
  element's document to ``/manager/web/measure/live`` and shows the returned
  candidates. The returned confirmation HTML is never loaded or evaluated.

Safety rules (see ``docs/internet-contract.md``):

* the browse view carries no app-key bridge. The page-bridge channel it does
  expose answers only media state, its own ``JawnBrowse`` tab request, the
  local ad-block picker and (in measure mode) the measure picker; an
  ``app_pubkey`` or ``open_manager`` request from a page is ignored;
* the ad-block picker runs in an isolated Qt script world, so a page cannot
  see or call it; its messages reach Python over a DOM event and are validated
  again here;
* TLS errors are accepted only for this install's own certificates (the
  leaf in ``server/fullchain.pem`` and, on a joined machine,
  ``server/house-ca.pem``), the rule the Qt shell uses; an unrelated
  certificate is rejected, and external ``file:`` and unknown schemes are
  refused;
* navigation to loopback, link-local and other private addresses is refused
  unless ``JAWNOS_BROWSE_ALLOW_PRIVATE=1``.
"""

import argparse
import collections
import ipaddress
import json
import logging
import os
import queue
import re
import socket
import stat
import sys
import threading
import time
import urllib.parse

from . import bridge, core, errorpage, gpu, keepawake, trust, usage
from .sites import normalise_url, registrable_domain
from .core_paths import data_dir, state_dir
from .core_secrets import manager_host

LOG = logging.getLogger("jawnos.browser")

KIND = "site"
SOURCE = "browser"
FLUSH_SECONDS = 30
MIN_SPAN_MS = 1000
MAX_SPAN_MS = 12 * 60 * 60 * 1000
MAX_PENDING = 1000

# The live document is capped at 1.5 MB before it leaves the page. The manager
# caps it at 2 MB again; this keeps a huge page from being copied twice.
MAX_MEASURE_HTML = 1572864

# The Browse profile is named and on-disk, under the house config directory.
# It is deliberately not the manager view's "jawnos" profile: the two stores
# must not share a cookie jar.
PROFILE_NAME = "jawnos-browse"
PROFILE_DIR_NAME = "browse-webengine"

# The one profile this process uses. It is held here, and parented to the
# QApplication rather than to a window, so closing a window can never release
# it while a page (and its renderer) is still alive. See browser_profile().
_PROFILE = None

# The address bar searches a phrase. DuckDuckGo is the house's own default
# general engine (perl/gb/03_engines_and_tools.pl), so a phrase typed in Browse
# lands somewhere the rest of the house already treats as neutral.
SEARCH_PREFIX = "https://duckduckgo.com/?q="

# --------------------------------------------------------------------------
# The ad-block standard
# --------------------------------------------------------------------------
# ``adblock.json`` in the browse data directory holds the person's own list:
#
#   {"version": 1, "enabled": true,
#    "sites": {"example.com": {"selectors": ["..."]}}}
#
# The baseline below ships with the window. It is deliberately small and
# readable: it blocks the hosts that serve display/video ads and hides the
# containers they leave behind. It is not an EasyList mirror; bug mode is the
# part that learns a site's own shapes.
ADBLOCK_FILE = "adblock.json"
ADBLOCK_VERSION = 1
MAX_SELECTOR_CHARS = 512
MAX_SELECTORS_PER_SITE = 500

# Hosts that serve advertisements. A subdomain matches too
# (``securepubads.g.doubleclick.net``). Keep this list to ad serving, not
# general analytics: an analytics request can be load-bearing for a page.
BASELINE_AD_HOSTS = (
    "2o7.net", "33across.com", "adform.net", "adnxs.com", "adroll.com",
    "ads.tubi.io", "adsafeprotected.com", "adsrvr.org", "advertising.com",
    "agkn.com", "amazon-adsystem.com", "bidswitch.net",
    "casalemedia.com", "criteo.com", "criteo.net", "demdex.net",
    "district-m.net", "doubleclick.net", "everesttech.net",
    "flashtalking.com", "freewheel.tv", "fwmrm.net",
    "googleadservices.com", "googlesyndication.com", "gumgum.com",
    "imrworldwide.com", "indexww.com", "innovid.com", "lijit.com",
    "mathtag.com", "media.net", "moatads.com", "omtrdc.net",
    "openx.net", "outbrain.com", "pubmatic.com", "quantserve.com",
    "rubiconproject.com", "scorecardresearch.com", "serving-sys.com",
    "sharethrough.com", "smartadserver.com", "sovrn.com",
    "spotxchange.com", "taboola.com", "tapad.com", "teads.tv",
    "tremorhub.com", "turn.com", "undertone.com", "yieldlab.net",
    "yieldmo.com", "zedo.com",
)

# Common containers an ad host leaves behind. These are specific names, not
# ``[class*="ad"]`` (which would also match "shadow" and "header") and not
# ``[class^="ad-"]`` (which would hide an "ad-free" page state).
BASELINE_COSMETIC_SELECTORS = (
    "ins.adsbygoogle",
    "[data-ad]",
    "[data-ads]",
    "[data-ad-slot]",
    "[data-ad-unit]",
    "[data-advertisement]",
    "[data-google-query-id]",
    "[id^='google_ads']",
    "[id^='div-gpt-ad']",
    "[id^='ad-slot']",
    "[id^='ad_slot']",
    "[id*='taboola']",
    "[id*='outbrain']",
    "[class~='ad']",
    "[class~='ads']",
    "[class~='advert']",
    "[class~='advertisement']",
    "[class~='adsbygoogle']",
    "[class~='sponsored']",
    "[class~='sponsor']",
    "[class*='ad-slot']",
    "[class*='ad-container']",
    "[class*='ad-wrapper']",
    "[class*='ad-banner']",
    "[class*='ad-unit']",
    "[class*='ad-placement']",
    "[class*='ad-zone']",
    "[class*='advertisement']",
    "[class*='sponsored']",
    "[class*='sponsor-']",
    "[class*='google-ad']",
    "[class*='gpt-ad']",
    "[class*='dfp-ad']",
    "[id*='ad-slot']",
    "[id*='ad-container']",
    "[id*='ad-banner']",
    "[id*='google_ads']",
    "[id*='div-gpt-ad']",
    "[aria-label='Advertisement']",
    "[aria-label='Advertisements']",
) + tuple(
    "%s[src*='//%s']" % (tag, host)
    for host in BASELINE_AD_HOSTS
    for tag in ("iframe", "img")
)


def is_ad_host(host):
    """True when ``host`` is one of the baseline ad hosts or a subdomain."""
    host = (host or "").strip().strip(".").lower()
    if not host:
        return False
    return any(host == name or host.endswith("." + name)
               for name in BASELINE_AD_HOSTS)


# External schemes this browser is willing to hand to the desktop. A page may
# link to anything; only these well-known handlers are delegated, so a
# ``file:`` or ``javascript:`` link can never reach an external program.
EXTERNAL_SCHEMES = frozenset({
    "mailto", "tel", "sms", "geo", "magnet", "bitcoin", "webcal",
    "irc", "ircs", "xmpp", "spotify", "steam",
})



# --------------------------------------------------------------------------
# Qt WebEngine, loaded without making ``--help`` depend on a display
# --------------------------------------------------------------------------
# PySide6 is imported here so the module's own helpers can be tested on a
# machine without Qt. The GUI entry point refuses cleanly when the import
# failed; nothing in this module falls back to GTK.
_QT_ERROR = None
try:  # pragma: no cover - the import result depends on the installed packages
    from PySide6.QtCore import (
        QEvent,
        QFile,
        QIODevice,
        QObject,
        QPoint,
        QPointF,
        QStandardPaths,
        QTimer,
        QUrl,
        Qt,
        Signal,
        Slot,
    )
    from PySide6.QtGui import (
        QDesktopServices,
        QIcon,
        QKeyEvent,
        QKeySequence,
        QMouseEvent,
        QShortcut,
    )
    from PySide6.QtWidgets import (
        QApplication,
        QButtonGroup,
        QDialog,
        QDialogButtonBox,
        QFileDialog,
        QHBoxLayout,
        QLabel,
        QLineEdit,
        QMainWindow,
        QMenu,
        QMessageBox,
        QProgressBar,
        QRadioButton,
        QScrollArea,
        QStatusBar,
        QTabWidget,
        QToolBar,
        QToolButton,
        QVBoxLayout,
        QWidget,
    )
    from PySide6.QtWebEngineCore import (
        QWebEngineDownloadRequest,
        QWebEnginePage,
        QWebEngineProfile,
        QWebEngineScript,
        QWebEngineSettings,
        QWebEngineUrlRequestInterceptor,
    )
    from PySide6.QtWebEngineWidgets import QWebEngineView
    try:
        from PySide6.QtWebEngineCore import QWebEnginePermission
    except Exception:
        QWebEnginePermission = None
    try:
        from PySide6.QtWebChannel import QWebChannel
    except Exception:
        QWebChannel = None
    # The window painter, the one certificate rule and the screen-capture
    # answer live in qt_shell; all are toolkit code shared with the manager
    # view, so they are imported rather than copied. qt_shell imports no
    # toolkit at module level.
    from .qt_shell import (black_page, prepare_wayland_env,
                           _allow_screen_capture, _permission_host)
    _QT_OK = True
except Exception as _exc:  # pragma: no cover - only without PySide6/Qt WebEngine
    _QT_OK = False
    _QT_ERROR = _exc
    QApplication = QWebEnginePage = QWebEngineProfile = None
    QWebEngineScript = QWebEngineSettings = QWebEngineView = None
    QWebEngineUrlRequestInterceptor = QWebEngineDownloadRequest = None
    QWebEnginePermission = QWebChannel = None
    QKeyEvent = QMouseEvent = QPoint = QPointF = None
    _allow_screen_capture = _permission_host = None
    # Every name the module subclasses at import time has to exist even here, or
    # the import dies with a NameError and the clean "Qt is required" path is
    # unreachable (QLineEdit is AddressEntry's base).
    QLineEdit = object
    QObject = QWidget = QMainWindow = QTabWidget = object
    black_page = prepare_wayland_env = None

if _QT_OK:
    _ObjectBase = QObject
    _WidgetBase = QWidget
    _MainWindowBase = QMainWindow
    _PageBase = QWebEnginePage
    _ViewBase = QWebEngineView
    _InterceptorBase = QWebEngineUrlRequestInterceptor
else:  # pragma: no cover
    _ObjectBase = _WidgetBase = _MainWindowBase = object
    _PageBase = _ViewBase = _InterceptorBase = object


# --------------------------------------------------------------------------
# Small pure helpers (importable without Qt)
# --------------------------------------------------------------------------

def browser_data_dir():
    """The browse window's own data store, separate from the manager's."""
    return os.path.join(data_dir(), "jawnos", "browser")


def profile_store_dir():
    """The Qt profile's on-disk store: ``~/.config/jawnos/browse-webengine``."""
    return os.path.join(core.config_dir(), PROFILE_DIR_NAME)


def browser_profile():
    """The one browse profile for this process, created on first use.

    A ``QWebEnginePage`` must never outlive its ``QWebEngineProfile``. A
    window-owned profile was deleted with its window, before the queued page
    deletions had run; Qt then printed "Release of profile requested but
    WebEnginePage still not deleted" and aborted the renderer (SIGTRAP),
    leaving a black window that only a desktop restart cleared. So the profile
    is parented to the application, cached for the life of the process, and
    every page uses it. Browse runs one window per process, so this is that
    window's profile as well; the storage name and on-disk paths are unchanged,
    so cookies and the disk cache still carry across restarts.
    """
    global _PROFILE
    if _PROFILE is not None:
        return _PROFILE
    store = profile_store_dir()
    try:
        os.makedirs(os.path.join(store, "storage"), exist_ok=True)
        os.makedirs(os.path.join(store, "cache"), exist_ok=True)
    except OSError as exc:
        LOG.warning("could not create the browse profile directory: %s", exc)
    profile = QWebEngineProfile(PROFILE_NAME, QApplication.instance())
    profile.setPersistentStoragePath(os.path.join(store, "storage"))
    profile.setCachePath(os.path.join(store, "cache"))
    profile.setPersistentCookiesPolicy(
        QWebEngineProfile.PersistentCookiesPolicy.ForcePersistentCookies)
    try:
        profile.setHttpCacheType(
            QWebEngineProfile.HttpCacheType.DiskHttpCache)
    except Exception:
        pass
    _PROFILE = profile
    return profile


def allow_private():
    """Whether private-network navigation was explicitly allowed."""
    value = (os.environ.get("JAWNOS_BROWSE_ALLOW_PRIVATE") or "").strip().lower()
    return value in ("1", "true", "yes", "on")


def blocked_host(uri):
    """True for loopback, link-local, or another private-network address.

    Hostnames are checked literally; resolving every name would block the UI
    and leak DNS, so this is the contract's named set (127/8, ::1, localhost,
    169.254/16) plus the RFC 1918 and IPv6 equivalents. A public name that
    resolves to a private address (DNS rebinding) is outside this check.
    """
    try:
        host = urllib.parse.urlsplit(uri or "").hostname or ""
    except ValueError:
        return True
    host = host.strip().strip("[]").rstrip(".").lower()
    if not host:
        return False
    if host in ("localhost", "localhost.localdomain"):
        return True
    if host.endswith(".localhost"):
        return True
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        return False
    mapped = getattr(address, "ipv4_mapped", None)
    if mapped is not None:
        address = mapped
    return bool(
        address.is_loopback
        or address.is_link_local
        or address.is_private
        or address.is_reserved
        or address.is_multicast
        or address.is_unspecified
    )


_SCHEME_RE = re.compile(r"^[a-z][a-z0-9+.-]*:", re.IGNORECASE)


def search_url(text):
    """A search URL for a phrase, or None when the text names a scheme.

    A phrase (spaces) or a bare word has no scheme, so it is a search. A
    mistyped scheme such as ``ftp://host`` is left alone: the browser refuses
    it instead of turning it into a query.
    """
    text = (text or "").strip()
    if not text:
        return None
    if "://" in text or _SCHEME_RE.match(text):
        return None
    return SEARCH_PREFIX + urllib.parse.quote_plus(text)


def address_url(text):
    """What the address bar means: an http(s) URL, or a search for a phrase."""
    return normalise_url(text) or search_url(text)


def manager_base(url):
    """``https://host:port`` from a manager URL, or None."""
    try:
        parts = urllib.parse.urlsplit(url or "")
    except ValueError:
        return None
    if parts.scheme not in ("http", "https") or not parts.netloc:
        return None
    return "%s://%s" % (parts.scheme, parts.netloc)


# --------------------------------------------------------------------------
# The local control socket
# --------------------------------------------------------------------------
# Browse is one window per user. A second launch -- the Guide's open_url, the
# Internet page, or a person running `jawnos-browse --url ...` -- hands its
# request to the running window over this socket and exits, so the same
# signed-in profile and history stay in one place. The socket belongs to the
# house user only (mode 0600) and is out of band: no page ever sees it, and it
# is not the manager's app-key bridge. A request is one validated JSON line.
CONTROL_SOCKET_ENV = "JAWNOS_BROWSE_SOCKET"
CONTROL_SOCKET_NAME = "browse-control.sock"
CONTROL_MAX_REQUEST = 65536
CONTROL_MAX_RESPONSE = 1048576
CONTROL_ACCEPT_TIMEOUT = 0.5
CONTROL_HANDLER_WAIT = 6.0
SNAPSHOT_MAX_TEXT = 8000
SNAPSHOT_MAX_CONTROLS = 60

# The read-only page snapshot script: visible text plus the controls the model
# may name by a key assigned on the page (data-jawnos-key). Password and hidden
# inputs are never listed, and no value from a password field is returned.
_SNAPSHOT_JS = r"""
(function () {
  try {
    var MAX = 60;
    var old = document.querySelectorAll('[data-jawnos-key]');
    for (var i = 0; i < old.length; i++) {
      old[i].removeAttribute('data-jawnos-key');
    }
    function clean(s, n) {
      s = String(s == null ? '' : s).replace(/\s+/g, ' ').replace(/^\s+|\s+$/g, '');
      return n && s.length > n ? s.slice(0, n) : s;
    }
    function visible(el) {
      try {
        var rect = el.getBoundingClientRect();
        if (rect.width <= 0 || rect.height <= 0) { return false; }
        var style = window.getComputedStyle(el);
        if (style && (style.display === 'none' || style.visibility === 'hidden')) { return false; }
        return true;
      } catch (e) { return false; }
    }
    function labelFor(el, tag) {
      var label = el.getAttribute('aria-label') || '';
      if (!label && el.labels && el.labels.length) {
        label = el.labels[0].innerText || el.labels[0].textContent || '';
      }
      if (!label) { label = el.getAttribute('placeholder') || el.getAttribute('title') || ''; }
      if (!label && (tag === 'input' || tag === 'textarea' || tag === 'select')) {
        label = el.getAttribute('name') || el.getAttribute('id') || '';
      }
      if (!label) { label = el.innerText || el.textContent || ''; }
      if (!label && el.querySelector) {
        var img = el.querySelector('img[alt]');
        if (img) { label = img.getAttribute('alt') || ''; }
      }
      if (!label) { label = el.getAttribute('alt') || ''; }
      return clean(label, 90);
    }
    var SEL = 'a[href], button, input, textarea, select, ' +
      '[role="button"], [role="link"], [role="textbox"], [role="tab"], ' +
      '[role="menuitem"], [role="checkbox"], [role="radio"], ' +
      '[tabindex]:not([tabindex="-1"])';
    var collected = [];
    var seenEls = [];
    var scanned = 0;
    function matchesSel(el) { try { return el.matches(SEL); } catch (e) { return false; } }
    function collectFrom(root) {
      if (!root || !root.querySelectorAll) { return; }
      var all = root.querySelectorAll('*');
      for (var i = 0; i < all.length; i++) {
        if (++scanned > 3000) { return; }
        var el = all[i];
        if (el.shadowRoot) { collectFrom(el.shadowRoot); }
        if (matchesSel(el) && seenEls.indexOf(el) < 0) {
          seenEls.push(el);
          collected.push(el);
        }
      }
    }
    function collectFrames(win, depth) {
      if (depth > 2) { return; }
      var fl = null;
      try { fl = win.frames; } catch (e) { return; }
      if (!fl) { return; }
      for (var i = 0; i < fl.length; i++) {
        try {
          var fw = fl[i];
          collectFrom(fw.document);
          collectFrames(fw, depth + 1);
        } catch (e) {}
      }
    }
    function findInRoot(root, key) {
      if (!root || !root.querySelectorAll) { return null; }
      var all = root.querySelectorAll('*');
      for (var i = 0; i < all.length; i++) {
        var el = all[i];
        if (el.getAttribute && el.getAttribute('data-jawnos-key') === key) { return el; }
        if (el.shadowRoot) { var s = findInRoot(el.shadowRoot, key); if (s) { return s; } }
      }
      return null;
    }
    function findKeyFn(key) {
      try {
        var d = document.querySelector('[data-jawnos-key="' + key + '"]');
        if (d) { return d; }
      } catch (e) {}
      var hit = findInRoot(document, key);
      if (hit) { return hit; }
      var inFrames = function (win, depth) {
        if (depth > 2) { return null; }
        var fl = null;
        try { fl = win.frames; } catch (e) { return null; }
        if (!fl) { return null; }
        for (var i = 0; i < fl.length; i++) {
          try {
            var fw = fl[i];
            var f = findInRoot(fw.document, key);
            if (f) { return f; }
            var n = inFrames(fw, depth + 1);
            if (n) { return n; }
          } catch (e) {}
        }
        return null;
      };
      return inFrames(window, 0);
    }
    collectFrom(document);
    collectFrames(window, 0);
    try { window.__jawnosFindKey = findKeyFn; } catch (e) {}
    for (var c0 = 0; c0 < collected.length; c0++) {
      try { collected[c0].removeAttribute('data-jawnos-key'); } catch (e) {}
    }
    var cands = [];
    for (var j = 0; j < collected.length; j++) {
      var el = collected[j];
      if (el.disabled || el.getAttribute('aria-disabled') === 'true') { continue; }
      var tag = (el.tagName || '').toLowerCase();
      var type = (el.getAttribute('type') || '').toLowerCase();
      if (tag === 'input' && (type === 'password' || type === 'hidden')) { continue; }
      var rect;
      try { rect = el.getBoundingClientRect(); } catch (e) { continue; }
      if (!rect || rect.width <= 0 || rect.height <= 0) { continue; }
      try {
        var view = (el.ownerDocument && el.ownerDocument.defaultView) || window;
        var style = view.getComputedStyle(el);
        if (style && (style.display === 'none' || style.visibility === 'hidden')) { continue; }
      } catch (e) { continue; }
      var inView = rect.bottom > 0 && rect.right > 0 &&
        rect.top < window.innerHeight && rect.left < window.innerWidth;
      cands.push({ el: el, tag: tag, type: type, inView: inView });
    }
    cands.sort(function (a, b) { return (b.inView ? 1 : 0) - (a.inView ? 1 : 0); });
    var controls = [];
    var nb = 0, nf = 0;
    for (var j = 0; j < cands.length && controls.length < MAX; j++) {
      var el = cands[j].el;
      var tag = cands[j].tag;
      var type = cands[j].type;
      var is_toggle = (tag === 'input' && (type === 'checkbox' || type === 'radio'));
      var field = (tag === 'input' || tag === 'textarea' || tag === 'select') && !is_toggle;
      if (tag === 'input' && (type === 'submit' || type === 'button' || type === 'reset' || type === 'image')) {
        field = false;
      }
      var key = field ? ('f' + (++nf)) : ('b' + (++nb));
      el.setAttribute('data-jawnos-key', key);
      var role = el.getAttribute('role') || '';
      if (!role) {
        if (tag === 'a') { role = 'link'; }
        else if (tag === 'select') { role = 'select'; }
        else if (tag === 'textarea') { role = 'textbox'; }
        else if (tag === 'input') {
          if (type === 'checkbox' || type === 'radio') { role = type; }
          else if (type === 'submit' || type === 'button' || type === 'reset' || type === 'image') { role = 'button'; }
          else { role = 'textbox'; }
        }
        else { role = 'button'; }
      }
      var item = { key: key, role: clean(role, 20), label: labelFor(el, tag), field: field };
      if (tag === 'a' && el.href) { item.href = clean(el.href, 300); }
      if (field && type !== 'file' && el.value !== undefined && el.value !== null) {
        item.value = clean(el.value, 140);
      }
      if (tag === 'select') {
        var opts = [];
        for (var k = 0; k < el.options.length && k < 30; k++) {
          var o = el.options[k];
          opts.push({ label: clean(o.textContent || '', 60),
                      value: clean(o.value || '', 60),
                      selected: !!o.selected });
        }
        item.options = opts;
      }
      if (is_toggle || tag === 'select') { item.checked = !!el.checked; }
      controls.push(item);
    }
    var text = String((document.body && document.body.innerText)
      || (document.documentElement && document.documentElement.innerText) || '');
    try {
      var frameText = function (win, depth) {
        if (depth > 2 || text.length > 12000) { return; }
        var fl = null;
        try { fl = win.frames; } catch (e) { return; }
        if (!fl) { return; }
        for (var i = 0; i < fl.length; i++) {
          try {
            var fw = fl[i];
            var ft = fw.document && fw.document.body && fw.document.body.innerText;
            if (ft) { text += '\n' + String(ft).slice(0, 2000); }
            frameText(fw, depth + 1);
          } catch (e) {}
        }
      };
      frameText(window, 0);
    } catch (e) {}
    var media = [];
    try {
      var mediaFrom = function (doc) {
        if (!doc || !doc.querySelectorAll || media.length >= 5) { return; }
        var ms = doc.querySelectorAll('video, audio');
        for (var m = 0; m < ms.length && media.length < 5; m++) {
          var me = ms[m];
          media.push({
            kind: me.tagName.toLowerCase(),
            paused: !!me.paused, muted: !!me.muted,
            time: isFinite(me.currentTime) ? Math.round(me.currentTime) : 0,
            duration: isFinite(me.duration) ? Math.round(me.duration) : 0,
            label: clean(me.title || me.getAttribute('aria-label') || '', 60)
          });
        }
      };
      mediaFrom(document);
      var frameMedia = function (win, depth) {
        if (depth > 2 || media.length >= 5) { return; }
        var fl = null;
        try { fl = win.frames; } catch (e) { return; }
        if (!fl) { return; }
        for (var i = 0; i < fl.length; i++) {
          try { mediaFrom(fl[i].document); frameMedia(fl[i], depth + 1); } catch (e) {}
        }
      };
      frameMedia(window, 0);
    } catch (e) {}
    return JSON.stringify({ controls: controls, text: text, media: media });
  } catch (e) {
    return JSON.stringify({ controls: [], text: '', error: String(e) });
  }
})()
"""

# Destructive labels are refused for a browser click, mirroring the manager
# page agent's list. A destructive control needs the person's own confirmation.
_CONTROL_DESTRUCTIVE = re.compile(
    r"\b(send|pay|buy|purchase|checkout|transfer|withdraw|donate|subscribe|"
    r"delete|remove|wipe|format|shutdown|reboot|unlock|log out|logout|sign out)\b",
    re.IGNORECASE)
_CONTROL_KEY_RE = re.compile(r"^[bf][0-9]{1,3}$")


def control_socket_path():
    """The per-user socket the running Browse window listens on."""
    override = (os.environ.get(CONTROL_SOCKET_ENV) or "").strip()
    if override:
        return override
    return os.path.join(state_dir(), CONTROL_SOCKET_NAME)


def control_expect(raw):
    """Validate the optional expectation object on a request."""
    if raw is None:
        return {}, None
    if not isinstance(raw, dict):
        return None, "expect must be an object"
    out = {}
    for name in ("url_contains", "title_contains", "text_contains"):
        value = raw.get(name)
        if value is None:
            continue
        if not isinstance(value, str) or not value.strip():
            return None, "expect values must be text"
        out[name] = value[:200]
    if not out:
        return None, "expect needs url_contains, title_contains or text_contains"
    return out, None


def control_clean_text(value, limit):
    if not isinstance(value, str):
        return ""
    value = " ".join(value.split())
    if limit and len(value) > limit:
        value = value[:limit]
    return value


def snapshot_controls(raw, limit=SNAPSHOT_MAX_CONTROLS):
    """Sanitize the page's control list into the bounded keyed shape."""
    if not isinstance(raw, list):
        return []
    out, seen = [], set()
    for item in raw:
        if len(out) >= limit:
            break
        if not isinstance(item, dict):
            continue
        key = item.get("key")
        if not isinstance(key, str) or not _CONTROL_KEY_RE.match(key) or key in seen:
            continue
        seen.add(key)
        entry = {
            "key": key,
            "role": control_clean_text(item.get("role"), 20),
            "label": control_clean_text(item.get("label"), 90),
            "field": bool(item.get("field")) or key.startswith("f"),
        }
        href = control_clean_text(item.get("href"), 300)
        if href:
            entry["href"] = href
        value = control_clean_text(item.get("value"), 140)
        if value:
            entry["value"] = value
        if "checked" in item:
            entry["checked"] = bool(item.get("checked"))
        raw_options = item.get("options")
        if isinstance(raw_options, list):
            options = []
            for option in raw_options[:30]:
                if not isinstance(option, dict):
                    continue
                label = control_clean_text(option.get("label"), 60)
                opt_value = control_clean_text(option.get("value"), 60)
                if not label and not opt_value:
                    continue
                clean_option = {"label": label, "value": opt_value}
                if option.get("selected"):
                    clean_option["selected"] = True
                options.append(clean_option)
            if options:
                entry["options"] = options
        out.append(entry)
    return out


def snapshot_media(raw):
    """Sanitize the page's media elements into the bounded shape."""
    if not isinstance(raw, list):
        return []
    out = []
    for item in raw[:5]:
        if not isinstance(item, dict):
            continue
        kind = str(item.get("kind") or "").lower()
        if kind not in ("video", "audio"):
            continue
        def _secs(value):
            if isinstance(value, bool) or not isinstance(value, (int, float)):
                return 0
            return max(0, min(86400, int(value)))
        out.append({
            "kind": kind,
            "label": control_clean_text(item.get("label"), 60),
            "paused": bool(item.get("paused")),
            "muted": bool(item.get("muted")),
            "time": _secs(item.get("time")),
            "duration": _secs(item.get("duration")),
        })
    return out


def snapshot_payload(url, title, loading, text, limit=SNAPSHOT_MAX_TEXT, controls=None, media=None, focused=False):
    """The read-only page snapshot, with visible text and controls capped."""
    if not isinstance(url, str):
        url = ""
    if not isinstance(title, str):
        title = ""
    if not isinstance(text, str):
        text = ""
    if not isinstance(limit, int) or isinstance(limit, bool) or limit <= 0:
        limit = SNAPSHOT_MAX_TEXT
    truncated = len(text) > limit
    if truncated:
        text = text[:limit]
    return {
        "ok": True,
        "url": url,
        "title": title,
        "loading": bool(loading),
        "text": text,
        "truncated": truncated,
        "controls": snapshot_controls(controls),
        "media": snapshot_media(media),
        "focused": bool(focused),
    }


def control_expect_check(snapshot, expect):
    """Check a snapshot against an expect object -> {verified, verify_miss}."""
    if not isinstance(expect, dict) or not expect:
        return {}
    hay = {
        "url_contains": str(snapshot.get("url") or "").lower(),
        "title_contains": str(snapshot.get("title") or "").lower(),
        "text_contains": str(snapshot.get("text") or "").lower(),
    }
    miss = []
    for name in ("url_contains", "title_contains", "text_contains"):
        want = expect.get(name)
        if not isinstance(want, str) or not want:
            continue
        if want.lower() not in hay[name]:
            miss.append(name)
    return {"verified": 1 if not miss else 0, "verify_miss": miss}


def resolve_tab_target(tabs, target):
    """Find one tab by its listed index, or a unique title/URL fragment.

    Tabs are plain dicts {index, title, url, active} in tab-strip order;
    the index form is copied from a tabs listing, the text form matches one
    tab's title or address, case-insensitively, and refuses ambiguity.
    """
    if not isinstance(tabs, list) or not tabs:
        return None, "There is no tab to use."
    if isinstance(target, bool):
        return None, "Which tab should I use?"
    if isinstance(target, int):
        for tab in tabs:
            if tab.get("index") == target:
                return target, None
        return None, "There is no tab %d; ask for the tab list." % target
    if not isinstance(target, str) or not target.strip():
        return None, "Which tab should I use?"
    want = " ".join(target.split()).strip()
    if want.isdigit():
        return resolve_tab_target(tabs, int(want))
    low = want.lower()
    hits = [tab["index"] for tab in tabs
            if low in str(tab.get("title") or "").lower()
            or low in str(tab.get("url") or "").lower()]
    if len(hits) == 1:
        return hits[0], None
    if len(hits) > 1:
        return None, "More than one tab matches \"%s\"; use its number from the tab list." % want
    return None, "I could not find a tab matching \"%s\"." % want


def wait_want_match(snapshot, want):
    """Does a snapshot meet every wait_for condition given?"""
    if not isinstance(want, dict) or not want:
        return False
    hay = {
        "url_contains": str(snapshot.get("url") or "").lower(),
        "title_contains": str(snapshot.get("title") or "").lower(),
        "text_contains": str(snapshot.get("text") or "").lower(),
    }
    for name, needle in hay.items():
        value = want.get(name)
        if value is not None and str(value).lower() not in needle:
            return False
    label = want.get("label")
    if label is not None:
        low = str(label).lower()
        controls = snapshot.get("controls") if isinstance(snapshot.get("controls"), list) else []
        if not any(low in str(c.get("label") or "").lower()
                   for c in controls if isinstance(c, dict)):
            return False
    return True


def resolve_control_target(controls, target):
    """Find one control by key, or by a unique label -> (key, error)."""
    if not isinstance(target, str):
        return None, "Which control should I use?"
    want = " ".join(target.split()).strip()
    if not want:
        return None, "Which control should I use?"
    if _CONTROL_KEY_RE.match(want):
        for item in controls or []:
            if item.get("key") == want:
                return want, None
        return None, "That control is no longer on the page; read the page again."
    low = want.lower()
    exact, partial = [], []
    for item in controls or []:
        label = str(item.get("label") or "").strip().lower()
        if not label:
            continue
        if label == low:
            exact.append(item["key"])
        elif low in label or label in low:
            partial.append(item["key"])
    hits = exact if exact else partial
    if len(hits) == 1:
        return hits[0], None
    if len(hits) > 1:
        return None, "More than one control matches \"%s\" (%s); use one key." % (
            want, ", ".join(hits[:6]))
    return None, "I could not find \"%s\" on the page." % want


def control_is_destructive(control):
    text = " ".join(str(control.get(k) or "") for k in ("label", "role"))
    return bool(_CONTROL_DESTRUCTIVE.search(text))


# Closed keyboard vocabulary for a browser key. Delete/Backspace and the
# machine-level modifiers need the person's own confirmation, so they are not
# sent by this capability; fill replaces text without deleting by key.
_CONTROL_KEYS = {
    "enter": "enter", "return": "enter",
    "escape": "escape", "esc": "escape",
    "tab": "tab", "space": "space",
    "arrowup": "up", "up": "up",
    "arrowdown": "down", "down": "down",
    "arrowleft": "left", "left": "left",
    "arrowright": "right", "right": "right",
    "home": "home", "end": "end",
    "pageup": "pageup", "pagedown": "pagedown",
}
_CONTROL_KEYS_REFUSED = {
    "delete": "Deleting with delete or backspace needs the person's confirmation; use fill to replace the field's text.",
    "del": "Deleting with delete or backspace needs the person's confirmation; use fill to replace the field's text.",
    "backspace": "Deleting with delete or backspace needs the person's confirmation; use fill to replace the field's text.",
}


def control_key_parse(raw_key, raw_mods=None):
    """Normalise a browser key request -> (request, error)."""
    if not isinstance(raw_key, str) or not raw_key.strip():
        return None, "missing key"
    name = "".join(raw_key.split()).lower()
    if name in _CONTROL_KEYS_REFUSED:
        return None, _CONTROL_KEYS_REFUSED[name]
    canonical = _CONTROL_KEYS.get(name)
    if not canonical:
        return None, ("I do not know that key. Use Enter, Escape, Tab, Space, "
                      "the arrows, Home, End, PageUp, PageDown, or shift with one.")
    mods = ""
    if isinstance(raw_mods, str):
        mods = raw_mods
    elif isinstance(raw_mods, list):
        mods = " ".join(str(m) for m in raw_mods if isinstance(m, str))
    elif raw_mods is not None:
        return None, "mods must be a word or a list"
    held = []
    for part in mods.replace("+", " ").replace(",", " ").split():
        m = part.strip().lower()
        if not m:
            continue
        if m in ("ctrl", "control", "alt", "meta", "cmd", "command"):
            return None, ("Pressing with ctrl, alt or meta changes the machine "
                          "rather than the page; I need a confirmation before I send it.")
        if m in ("shift",):
            if m not in held:
                held.append(m)
            continue
        return None, "Only shift can be held with a browser key."
    request = {"cmd": "key", "key": canonical}
    if held:
        request["mods"] = held
    return request, None


def _control_tab_target(payload):
    """A tab target as listed (number) or as text, for switch/close."""
    raw = payload.get("target", payload.get("tab", payload.get("index")))
    if isinstance(raw, bool):
        return None, "tab target must be a number or text"
    if isinstance(raw, int):
        return raw, None
    if isinstance(raw, str) and raw.strip():
        return control_clean_text(raw, 120), None
    return None, "missing tab target"


def control_parse_request(raw):
    """Validate one control request line -> (request, error).

    Only the small closed vocabulary is accepted: open/navigate (an http or
    https address, optionally in a new tab), search (the browser's own search),
    click, hover, fill/type, select, key, scroll, back, forward, reload, focus,
    read/snapshot and ping. Anything else is refused before it reaches a page.
    Tabs (tabs/switch_tab/new_tab/close_tab), wait_for, find in the page and
    media (play/pause/toggle/mute/unmute/fullscreen) rides the same socket.
    """
    if not isinstance(raw, str):
        return None, "empty request"
    text = raw.strip()
    if not text:
        return None, "empty request"
    if len(text.encode("utf-8", "replace")) > CONTROL_MAX_REQUEST:
        return None, "request too large"
    try:
        payload = json.loads(text)
    except (ValueError, TypeError):
        return None, "invalid JSON"
    if not isinstance(payload, dict):
        return None, "request must be an object"
    cmd = payload.get("cmd")
    if not isinstance(cmd, str) or not cmd.strip():
        return None, "missing cmd"
    cmd = cmd.strip().lower()
    expect, exp_error = control_expect(payload.get("expect"))
    if exp_error:
        return None, exp_error
    if cmd in ("open", "navigate"):
        raw_url = payload.get("url")
        if not isinstance(raw_url, str) or not raw_url.strip():
            return None, "missing url"
        uri = normalise_url(raw_url)
        if not uri:
            return None, "not an http or https address"
        new_tab = payload.get("new_tab", True)
        if not isinstance(new_tab, bool):
            return None, "new_tab must be true or false"
        request = {"cmd": "open", "url": uri, "new_tab": new_tab}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "search":
        raw_q = payload.get("query")
        if not isinstance(raw_q, str) or not raw_q.strip():
            return None, "missing query"
        request = {"cmd": "search", "query": control_clean_text(raw_q, 300)}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd in ("read", "snapshot"):
        request = {"cmd": "read"}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "click":
        target = payload.get("target")
        if not isinstance(target, str) or not target.strip():
            return None, "missing target"
        request = {"cmd": "click", "target": control_clean_text(target, 120)}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd in ("fill", "type"):
        target = payload.get("target")
        if not isinstance(target, str) or not target.strip():
            return None, "missing target"
        if "text" not in payload:
            return None, "missing text"
        text = payload.get("text")
        if not isinstance(text, str):
            return None, "text must be text"
        if len(text) > 2000:
            return None, "text is too long"
        request = {"cmd": cmd, "target": control_clean_text(target, 120),
                   "text": text}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "hover":
        target = payload.get("target")
        if not isinstance(target, str) or not target.strip():
            return None, "missing target"
        request = {"cmd": "hover", "target": control_clean_text(target, 120)}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "select":
        target = payload.get("target")
        if not isinstance(target, str) or not target.strip():
            return None, "missing target"
        raw_option = payload.get("text") if "text" in payload else payload.get("value")
        if not isinstance(raw_option, str) or not raw_option.strip():
            return None, "missing option"
        if len(raw_option) > 200:
            return None, "option is too long"
        request = {"cmd": "select", "target": control_clean_text(target, 120),
                   "text": control_clean_text(raw_option, 200)}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "key":
        raw_key = payload.get("key") if "key" in payload else payload.get("name")
        raw_mods = payload.get("mods") if "mods" in payload else payload.get("modifiers")
        request, key_error = control_key_parse(raw_key, raw_mods)
        if key_error:
            return None, key_error
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "scroll":
        direction = payload.get("direction", "down")
        if not isinstance(direction, str):
            return None, "direction must be up or down"
        direction = direction.strip().lower()
        if direction in ("forward", "scroll_forward", "down"):
            direction = "down"
        elif direction in ("backward", "scroll_backward", "up"):
            direction = "up"
        else:
            return None, "direction must be up or down"
        amount = payload.get("amount", 3)
        if isinstance(amount, str) and amount.strip().isdigit():
            amount = int(amount.strip())
        if isinstance(amount, bool) or not isinstance(amount, int):
            return None, "amount must be a number of steps"
        amount = max(1, min(20, amount))
        request = {"cmd": "scroll", "direction": direction, "amount": amount}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "tabs":
        request = {"cmd": "tabs"}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd in ("switch_tab", "close_tab"):
        target, tab_error = _control_tab_target(payload)
        if tab_error:
            if cmd == "switch_tab":
                return None, tab_error
            target = None
        request = {"cmd": cmd}
        if target is not None:
            request["target"] = target
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "new_tab":
        request = {"cmd": "new_tab"}
        if "url" in payload and payload.get("url") is not None:
            raw_url = payload.get("url")
            if not isinstance(raw_url, str) or not raw_url.strip():
                return None, "missing url"
            uri = normalise_url(raw_url)
            if not uri:
                return None, "not an http or https address"
            request["url"] = uri
        if expect:
            request["expect"] = expect
        return request, None
    if cmd in ("wait_for", "wait"):
        want = {}
        for name, keys, limit in (
                ("text_contains", ("text_contains", "text", "query", "contains"), 300),
                ("url_contains", ("url_contains", "url"), 300),
                ("title_contains", ("title_contains", "title"), 200),
                ("label", ("label",), 120)):
            for key in keys:
                if key not in payload or payload.get(key) is None:
                    continue
                value = payload.get(key)
                if not isinstance(value, str) or not value.strip():
                    return None, "wait_for values must be text"
                want[name] = control_clean_text(value, limit)
                break
        if not want:
            return None, "wait_for needs a text, url, title or label to wait for"
        raw_timeout = payload.get("timeout", 15)
        if isinstance(raw_timeout, str) and raw_timeout.strip().isdigit():
            raw_timeout = int(raw_timeout.strip())
        if isinstance(raw_timeout, bool) or not isinstance(raw_timeout, (int, float)):
            return None, "timeout must be a number of seconds"
        timeout = max(1, min(60, int(round(float(raw_timeout)))))
        return {"cmd": "wait_for", "want": want, "timeout": timeout}, None
    if cmd == "find":
        raw_q = payload.get("query") if "query" in payload else payload.get("text")
        if not isinstance(raw_q, str) or not raw_q.strip():
            return None, "missing query"
        nxt = payload.get("next", False)
        if not isinstance(nxt, bool):
            return None, "next must be true or false"
        request = {"cmd": "find", "query": control_clean_text(raw_q, 300), "next": nxt}
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "media":
        raw_action = payload.get("action") or payload.get("media_action") or payload.get("op")
        if not isinstance(raw_action, str) or not raw_action.strip():
            return None, "missing media action"
        media_action = "_".join(raw_action.strip().lower().replace("-", " ").split())
        media_action = {"play_pause": "toggle", "playpause": "toggle",
                        "resume": "play", "stop": "pause",
                        "full_screen": "fullscreen"}.get(media_action, media_action)
        if media_action not in ("play", "pause", "toggle", "mute", "unmute",
                                "fullscreen", "exit_fullscreen", "seek"):
            return None, "media action must be play, pause, toggle, mute, unmute, fullscreen, exit_fullscreen or seek"
        request = {"cmd": "media", "action": media_action}
        if media_action == "seek":
            got_seek = False
            for src, dst, lo, hi in (("position", "position", 0.0, 86400.0),
                                     ("seconds", "position", 0.0, 86400.0),
                                     ("percent", "percent", 0.0, 100.0),
                                     ("percentage", "percent", 0.0, 100.0)):
                if dst in request or src not in payload or payload.get(src) is None:
                    continue
                raw_num = payload.get(src)
                if isinstance(raw_num, str) and raw_num.strip().isdigit():
                    raw_num = int(raw_num.strip())
                if isinstance(raw_num, bool) or not isinstance(raw_num, (int, float)):
                    return None, "seek position must be seconds or a percent"
                request[dst] = max(lo, min(hi, float(raw_num)))
                got_seek = True
            if not got_seek:
                return None, "seek needs a position in seconds or a percent"
        if expect:
            request["expect"] = expect
        return request, None
    if cmd == "download":
        request = {"cmd": "download"}
        if "url" in payload and payload.get("url") is not None:
            raw_url = payload.get("url")
            if not isinstance(raw_url, str) or not raw_url.strip():
                return None, "missing url"
            uri = normalise_url(raw_url)
            if not uri:
                return None, "not an http or https address"
            request["url"] = uri
        if "target" in payload and payload.get("target") is not None:
            raw_target = payload.get("target")
            if not isinstance(raw_target, str) or not raw_target.strip():
                return None, "missing target"
            request["target"] = control_clean_text(raw_target, 120)
        if "filename" in payload and payload.get("filename") is not None:
            raw_name = payload.get("filename")
            if not isinstance(raw_name, str) or not raw_name.strip():
                return None, "filename must be text"
            request["filename"] = control_clean_text(raw_name, 120)
        if "url" not in request and "target" not in request:
            return None, "download needs a url or a target control"
        if expect:
            request["expect"] = expect
        return request, None
    if cmd in ("back", "forward", "reload", "focus", "ping"):
        request = {"cmd": cmd}
        if expect and cmd in ("back", "forward", "reload"):
            request["expect"] = expect
        return request, None
    return None, "unknown command"


def _control_connect(path, timeout):
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout)
    try:
        sock.connect(path)
    except OSError:
        sock.close()
        raise
    return sock


def control_request(payload, socket_path=None, timeout=4.0):
    """Send one JSON request to the running Browse window.

    Returns the answer dict, or None when no window is listening. The caller
    treats the page text as untrusted context and never logs it.
    """
    path = socket_path or control_socket_path()
    try:
        data = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
    except (TypeError, ValueError):
        return {"ok": False, "error": "the request could not be encoded"}
    if len(data) > CONTROL_MAX_REQUEST:
        return {"ok": False, "error": "request too large"}
    try:
        sock = _control_connect(path, timeout)
    except OSError:
        return None
    try:
        sock.sendall(data)
        raw = b""
        while b"\n" not in raw and len(raw) < CONTROL_MAX_RESPONSE:
            chunk = sock.recv(65536)
            if not chunk:
                break
            raw += chunk
    except OSError:
        return None
    finally:
        try:
            sock.close()
        except OSError:
            pass
    first = raw.split(b"\n", 1)[0]
    try:
        answer = json.loads(first.decode("utf-8", "replace"))
    except ValueError:
        answer = None
    if not isinstance(answer, dict):
        return {"ok": False, "error": "the browser returned an unreadable answer"}
    return answer


def _control_listening(path):
    try:
        sock = _control_connect(path, 0.3)
    except OSError:
        return False
    try:
        sock.close()
    except OSError:
        pass
    return True


def control_listen(path=None, logger=None):
    """Bind and listen on the control socket, or None when another window owns it.

    A socket file left by a dead process is replaced; a live listener's file
    is never unlinked. The socket is user-only (0600).
    """
    path = path or control_socket_path()
    log = logger or LOG
    parent = os.path.dirname(path) or "."
    try:
        os.makedirs(parent, mode=0o700, exist_ok=True)
    except OSError as exc:
        log.warning("could not create the browse control directory: %s", exc)
        return None
    for attempt in (0, 1):
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        try:
            sock.bind(path)
        except OSError:
            sock.close()
            if attempt == 0 and not _control_listening(path):
                try:
                    mode = os.lstat(path).st_mode
                except OSError:
                    mode = None
                if mode is not None and stat.S_ISSOCK(mode):
                    try:
                        os.unlink(path)
                        continue
                    except OSError:
                        return None
            return None
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
        try:
            sock.listen(8)
            sock.settimeout(CONTROL_ACCEPT_TIMEOUT)
        except OSError:
            try:
                sock.close()
            except OSError:
                pass
            try:
                os.unlink(path)
            except OSError:
                pass
            return None
        return sock
    return None


class BrowseControlServer:
    """A user-only Unix socket that hands requests to the GUI window.

    The accept loop runs on a daemon thread; ``handler(request)`` is called
    there and returns an answer dict. The window's handler marshals the work
    onto its GUI thread and waits, so no page is ever touched from this thread.
    """

    def __init__(self, listener, path, handler, logger=None):
        self._listen = listener
        self.path = path
        self._handler = handler
        self._log = logger or LOG
        self._stop = threading.Event()
        self._thread = None

    @classmethod
    def start_listener(cls, listener, path, handler, logger=None):
        server = cls(listener, path, handler, logger=logger)
        server._thread = threading.Thread(
            target=server._serve, name="browse-control", daemon=True)
        server._thread.start()
        return server

    def _serve(self):
        while not self._stop.is_set():
            try:
                conn, _ = self._listen.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            if self._stop.is_set():
                try:
                    conn.close()
                except OSError:
                    pass
                break
            try:
                self._handle_connection(conn)
            except Exception:
                self._log.exception("browse control request failed")
                try:
                    conn.close()
                except OSError:
                    pass

    def _handle_connection(self, conn):
        with conn:
            try:
                conn.settimeout(4.0)
                raw = b""
                while b"\n" not in raw and len(raw) <= CONTROL_MAX_REQUEST:
                    chunk = conn.recv(65536)
                    if not chunk:
                        break
                    raw += chunk
            except OSError:
                return
            text = raw.split(b"\n", 1)[0].decode("utf-8", "replace")
            request, error = control_parse_request(text)
            if error:
                answer = {"ok": False, "error": error}
            else:
                try:
                    answer = self._handler(request)
                except Exception:
                    self._log.exception("browse control handler failed")
                    answer = {"ok": False, "error": "the browser could not answer"}
                if not isinstance(answer, dict):
                    answer = {"ok": False, "error": "the browser could not answer"}
            try:
                line = (json.dumps(answer, separators=(",", ":")) + "\n").encode("utf-8")
            except (TypeError, ValueError):
                line = b'{"ok":false,"error":"the browser could not answer"}\n'
            if len(line) > CONTROL_MAX_RESPONSE:
                line = b'{"ok":false,"error":"the answer is too large"}\n'
            try:
                conn.sendall(line)
            except OSError:
                pass

    def stop(self):
        self._stop.set()
        try:
            self._listen.close()
        except OSError:
            pass
        if self._thread is not None and self._thread is not threading.current_thread():
            self._thread.join(timeout=2.0)
        try:
            if os.path.exists(self.path):
                os.unlink(self.path)
        except OSError:
            pass


def forward_to_running(args, socket_path=None):
    """Hand a launch to the running Browse window.

    Returns the window's answer dict when it was listening, or None so the
    caller starts a window of its own. A browse-mode launch forwards its
    address (or a focus request without one); measure mode and ``--check``
    never forward, because the picker and the offscreen check are their own
    windows.
    """
    if getattr(args, "check", False):
        return None
    if getattr(args, "mode", "browse") == "measure":
        return None
    raw = (getattr(args, "url", "") or "").strip()
    if raw:
        uri = normalise_url(raw)
        if not uri:
            return None
        payload = {"cmd": "open", "url": uri, "new_tab": True}
    else:
        payload = {"cmd": "focus"}
    return control_request(payload, socket_path=socket_path, timeout=4.0)


# --------------------------------------------------------------------------
# The manager client
# --------------------------------------------------------------------------

class BrowseClient(usage.ManagerClient):
    """The existing manager client, with a public form poster.

    ``ManagerClient`` posts usage spans and keeps the stored ticket's session
    cookie. The measure routes need the same authenticated POST for arbitrary
    paths; ``post_form`` is that public wrapper. ``--manager`` is used only as
    a fallback base when no ticket could mint a session (a ticket-derived base
    carries the cookie, which a different host would not).
    """

    def __init__(self, manager=None, logger=None):
        super().__init__(logger=logger)
        self.manager_base = manager_base(manager)

    def post_form(self, path, data=None):
        return self._request(path, data)

    def _login_locked(self):
        minted = super()._login_locked()
        if not minted and self.manager_base:
            self._base = self.manager_base
        return minted


# --------------------------------------------------------------------------
# Site-time accounting
# --------------------------------------------------------------------------

class SiteUsage:
    """Turn the focused tab's site into queued ``kind=site`` spans.

    The accounting rule is the contract's: count the focused tab's registrable
    domain while this window is foreground. Background tabs, a blurred window
    and internal error pages contribute nothing. Spans are queued and posted
    every :data:`FLUSH_SECONDS` (and on close), like the Sway watcher, so a
    crash cannot lose more than the last half-minute.
    """

    def __init__(self, client, logger=None):
        self.client = client
        self.log = logger or LOG
        self._lock = threading.RLock()
        self._queue = collections.deque()
        self._current = None
        self._stopped = False

    # ---- state -----------------------------------------------------------

    def visit(self, key, url, title):
        """The focused tab now shows ``key``/``url``; close any other span."""
        with self._lock:
            if self._stopped:
                return
            if not key:
                self._close_locked()
                return
            if self._current and self._current["key"] == key:
                # A page-to-page move on the same site is the same visit. The
                # phone already keeps its span this way; closing on a URL
                # change is what split one site visit into an appointment per
                # page.
                self._current["url"] = url or ""
                self._current["title"] = title or self._current.get("title") or ""
                return
            self._close_locked()
            self._current = {
                "key": key,
                "url": url or "",
                "title": title or "",
                "started_at": usage.now_ms(),
            }

    def idle(self):
        """Nothing is being viewed: close the open span."""
        with self._lock:
            self._close_locked()

    def _close_locked(self, stamp=None):
        if not self._current:
            return
        stamp = usage.now_ms() if stamp is None else int(stamp)
        start = int(self._current["started_at"])
        if stamp > start:
            self._emit_locked(self._current, start, stamp)
        self._current = None

    def _emit_locked(self, current, start, end):
        # The manager rejects a span over 12 h; slice a suspend gap instead of
        # losing the whole span to its clamp.
        while end - start > MAX_SPAN_MS:
            self._queued_locked(current, start, start + MAX_SPAN_MS)
            start += MAX_SPAN_MS
        if end - start >= MIN_SPAN_MS:
            self._queued_locked(current, start, end)

    def _queued_locked(self, current, start, end):
        if len(self._queue) >= MAX_PENDING:
            self._queue.popleft()
            self.log.warning("usage queue full; dropped the oldest span")
        self._queue.append({
            "kind": KIND,
            "key": current["key"],
            "started_at": int(start),
            "ended_at": int(end),
            "idle_ms": 0,
            "source": SOURCE,
            "url": current.get("url") or "",
            "title": current.get("title") or "",
        })

    # ---- posting ---------------------------------------------------------

    def flush(self, roll=False):
        """Post queued spans; with ``roll``, also close and restart the open one."""
        with self._lock:
            if roll and self._current:
                stamp = usage.now_ms()
                self._emit_locked(self._current, int(self._current["started_at"]), stamp)
                self._current["started_at"] = stamp
        while True:
            with self._lock:
                if not self._queue:
                    break
                record = self._queue.popleft()
            if self._post(record):
                continue
            with self._lock:
                self._queue.appendleft(record)
            break

    def _post(self, record):
        if self.client is None:
            return True
        return self.client.post_session(record)

    def shutdown(self):
        """Close the open span and try to post everything before exit."""
        with self._lock:
            if self._stopped:
                return
            self._stopped = True
            self._close_locked()
        # A dead manager must not hold the window open. The queue is small, so
        # a short join is enough; unsent spans are lost after it (no disk
        # spool in this slice).
        worker = threading.Thread(target=self.flush, name="browse-flush",
                                  daemon=True)
        worker.start()
        worker.join(2.5)


# --------------------------------------------------------------------------
# Local history
# --------------------------------------------------------------------------

class History:
    """A local JSONL history: url, title, visited_at (epoch ms)."""

    def __init__(self, path, limit=5000):
        self.path = path
        self.limit = max(100, int(limit or 5000))
        self.entries = []
        self._load()

    def _load(self):
        try:
            with open(self.path, "r", encoding="utf-8") as handle:
                for line in handle:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        entry = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(entry, dict):
                        continue
                    url = entry.get("url")
                    if not isinstance(url, str) or not url:
                        continue
                    try:
                        visited = int(entry.get("visited_at") or 0)
                    except (TypeError, ValueError):
                        visited = 0
                    self.entries.append({
                        "url": url,
                        "title": str(entry.get("title") or ""),
                        "visited_at": visited,
                    })
        except OSError:
            pass
        if len(self.entries) > self.limit:
            self.entries = self.entries[-self.limit:]

    def add(self, url, title):
        if not url:
            return
        now = usage.now_ms()
        if self.entries:
            last = self.entries[-1]
            if last.get("url") == url and now - int(last.get("visited_at") or 0) < 5000:
                if title:
                    last["title"] = title
                return
        entry = {"url": url, "title": title or "", "visited_at": now}
        self.entries.append(entry)
        if len(self.entries) > self.limit:
            self.entries = self.entries[-self.limit:]
        try:
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            with open(self.path, "a", encoding="utf-8") as handle:
                handle.write(json.dumps(entry, ensure_ascii=False) + "\n")
        except OSError as exc:
            LOG.debug("could not append history: %s", exc)

    def recent(self, limit=200):
        return list(reversed(self.entries[-max(1, int(limit)):]))


# --------------------------------------------------------------------------
# The person's block list
# --------------------------------------------------------------------------

def _valid_selector(selector):
    """A selector fit to write into the block sheet, or ``""``.

    The list is injected as CSS text, so braces, semicolons, @rules and
    selector-list commas could smuggle extra rules. The picker never produces
    them; a forged message might try.
    """
    if not isinstance(selector, str):
        return ""
    selector = selector.strip()
    if not selector or len(selector) > MAX_SELECTOR_CHARS:
        return ""
    if any(ch in selector for ch in "{};@,\r\n\0"):
        return ""
    if "/*" in selector or "*/" in selector:
        return ""
    return selector


_DOMAIN_RE = re.compile(r"^[a-z0-9](?:[a-z0-9.-]*[a-z0-9])?$")


class AdBlockStore:
    """The person's blocked-element list, one selector set per site.

    The key is the registrable domain, so a rule learned on
    ``www.tubitv.com`` also applies to ``tubitv.com``. Writes are atomic
    (a temp file then ``os.replace``): a crash never leaves a half-written
    list that the next start cannot read.
    """

    def __init__(self, path, logger=None):
        self.path = path
        self.log = logger or LOG
        self.enabled = True
        self._sites = {}
        self._lock = threading.Lock()
        self._load()

    def _load(self):
        try:
            with open(self.path, "r", encoding="utf-8") as handle:
                data = json.load(handle)
        except FileNotFoundError:
            return
        except (OSError, ValueError) as exc:
            self.log.warning("could not read the block list: %s", exc)
            return
        if not isinstance(data, dict):
            return
        self.enabled = data.get("enabled") is not False
        sites = data.get("sites")
        if not isinstance(sites, dict):
            return
        for domain, entry in sites.items():
            if not isinstance(domain, str) or not _DOMAIN_RE.match(domain):
                continue
            raw = entry.get("selectors") if isinstance(entry, dict) else entry
            if not isinstance(raw, list):
                continue
            selectors = []
            for item in raw:
                selector = _valid_selector(item)
                if selector and selector not in selectors:
                    selectors.append(selector)
                if len(selectors) >= MAX_SELECTORS_PER_SITE:
                    break
            if selectors:
                self._sites[domain] = selectors

    def _save_locked(self):
        data = {
            "version": ADBLOCK_VERSION,
            "enabled": bool(self.enabled),
            "sites": {
                domain: {"selectors": list(selectors)}
                for domain, selectors in self._sites.items() if selectors
            },
        }
        tmp = self.path + ".tmp"
        try:
            folder = os.path.dirname(self.path)
            if folder:
                os.makedirs(folder, exist_ok=True)
            with open(tmp, "w", encoding="utf-8") as handle:
                json.dump(data, handle, ensure_ascii=False, indent=2,
                          sort_keys=True)
                handle.write("\n")
            os.replace(tmp, self.path)
        except OSError as exc:
            self.log.warning("could not save the block list: %s", exc)
            try:
                os.unlink(tmp)
            except OSError:
                pass

    def set_enabled(self, enabled):
        with self._lock:
            self.enabled = bool(enabled)
            self._save_locked()

    def site_selectors(self, uri):
        """The person's selectors for the site that ``uri`` belongs to."""
        domain = registrable_domain(uri)
        if not domain:
            return []
        with self._lock:
            return list(self._sites.get(domain, []))

    def site_entries(self):
        """A copy of every site's selectors, for the injected sheet."""
        with self._lock:
            return {domain: list(selectors)
                    for domain, selectors in self._sites.items() if selectors}

    def add(self, uri, selector):
        """Add one selector; the site's new list, or ``None`` if refused."""
        selector = _valid_selector(selector)
        domain = registrable_domain(uri)
        if not selector or not domain:
            return None
        with self._lock:
            selectors = self._sites.setdefault(domain, [])
            if selector not in selectors:
                if len(selectors) >= MAX_SELECTORS_PER_SITE:
                    return None
                selectors.append(selector)
            self._save_locked()
            return list(selectors)

    def remove(self, uri, selector):
        """Remove one selector; the site's new list (possibly empty)."""
        domain = registrable_domain(uri)
        if not domain:
            return None
        with self._lock:
            selectors = self._sites.get(domain)
            if selectors is None:
                return []
            if selector in selectors:
                selectors.remove(selector)
            if not selectors:
                self._sites.pop(domain, None)
            self._save_locked()
            return list(selectors)

    def clear(self, uri):
        """Forget everything learned for the site."""
        domain = registrable_domain(uri)
        if not domain:
            return None
        with self._lock:
            self._sites.pop(domain, None)
            self._save_locked()
            return []


# --------------------------------------------------------------------------
# The in-page half: baseline sheet, per-site sheet and the bug picker
# --------------------------------------------------------------------------

_ADBLOCK_JS_TEMPLATE = r"""
(function () {
    if (window.__jawnosAdblock) { return; }
    var BASELINE = __JAWNOS_BASELINE__;
    var STYLE_ID = '__jawnos_adblock_style';
    var AD_NAME = /(^|[\s_-])(ad|ads|advert|advertisement|sponsor|sponsored|promo|promotion|banner)([\s_-]|$)/i;
    var site = [];
    var enabled = true;
    var armed = false;
    var overlay = null;
    var hovered = null;
    var savedOutline = null;
    var savedOffset = null;
    var savedCursor = null;

    function post(payload) {
        try {
            window.webkit.messageHandlers.jawnos_adblock.postMessage(
                JSON.stringify(payload));
            return true;
        } catch (e) {
            return false;
        }
    }

    function cssEscape(value) {
        if (window.CSS && CSS.escape) { return CSS.escape(value); }
        return String(value).replace(/([^a-zA-Z0-9_-])/g, '\\$1');
    }

    function inDocument(selector) {
        try { return document.querySelectorAll(selector).length; }
        catch (e) { return 0; }
    }

    function selectorFor(el) {
        if (!el || el.nodeType !== 1) { return ''; }
        if (el === document.documentElement) { return 'html'; }
        if (el.id) {
            var byId = '#' + cssEscape(el.id);
            if (inDocument(byId) === 1) { return byId; }
        }
        var parts = [];
        var node = el;
        while (node && node.nodeType === 1 &&
               node !== document.documentElement) {
            var tag = node.tagName.toLowerCase();
            var nth = 1;
            var sib = node;
            while (sib && sib.previousElementSibling) {
                sib = sib.previousElementSibling;
                if (sib.tagName === node.tagName) { nth++; }
            }
            parts.unshift(tag + ':nth-of-type(' + nth + ')');
            node = node.parentNode;
        }
        parts.unshift('html');
        return parts.join(' > ');
    }

    function stableClasses(el) {
        var out = [];
        var raw = (el.getAttribute('class') || '').split(/\s+/);
        for (var i = 0; i < raw.length && out.length < 3; i++) {
            var name = raw[i];
            if (!name || name.length > 40) { continue; }
            if (/^\d/.test(name)) { continue; }
            if (/(^|[-_])(css|sc|jsx|svelte)-?[a-z0-9]{4,}$/i.test(name)) {
                continue;
            }
            if (/[0-9a-f]{8,}/i.test(name)) { continue; }
            out.push(name);
        }
        return out;
    }

    function classSelector(el) {
        if (!el || el.nodeType !== 1) { return ''; }
        if (el === document.documentElement) { return 'html'; }
        var tag = el.tagName.toLowerCase();
        if (el.id) {
            var byId = '#' + cssEscape(el.id);
            if (inDocument(byId) === 1) { return byId; }
        }
        var names = stableClasses(el);
        // An ad-named class is meant to match every slot with that name, so a
        // multi-match selector is right here.
        for (var i = 0; i < names.length; i++) {
            if (!AD_NAME.test(names[i])) { continue; }
            var byTag = tag + '.' + cssEscape(names[i]);
            if (inDocument(byTag)) { return byTag; }
            var byClass = '.' + cssEscape(names[i]);
            if (inDocument(byClass)) { return byClass; }
        }
        if (names.length) {
            var combo = tag + '.' + names.map(cssEscape).join('.');
            if (inDocument(combo) === 1) { return combo; }
            for (var j = 0; j < names.length; j++) {
                var one = '.' + cssEscape(names[j]);
                if (inDocument(one) === 1) { return one; }
            }
        }
        return '';
    }

    function targetFor(el) {
        // The clicked thing is often a span inside a slot; walk up a little to
        // a container that names itself as an ad, so one tap removes the block.
        var node = el;
        for (var depth = 0; node && depth < 4; depth++) {
            if (node === document.body || node === document.documentElement) {
                break;
            }
            var name = (node.id || '') + ' ' +
                       (node.getAttribute('class') || '');
            if (AD_NAME.test(name)) { return node; }
            node = node.parentElement;
        }
        return el;
    }

    function styleNode() {
        var node = document.getElementById(STYLE_ID);
        if (!node) {
            node = document.createElement('style');
            node.id = STYLE_ID;
            node.type = 'text/css';
            var root = document.head || document.documentElement;
            if (!root) { return null; }
            root.appendChild(node);
        }
        return node;
    }

    function render() {
        var node = styleNode();
        if (!node) { return; }
        if (!enabled) { node.textContent = ''; return; }
        var list = BASELINE.concat(site);
        node.textContent = list.length ?
            list.join(',') + '{display:none !important;}' : '';
    }

    function apply(list) {
        site = Array.isArray(list) ? list.slice() : [];
        render();
    }

    function setEnabled(on) {
        enabled = !!on;
        render();
    }

    function add(selector) {
        if (!selector) { return; }
        if (site.indexOf(selector) === -1) { site.push(selector); }
        render();
    }

    function remove(selector) {
        var at = site.indexOf(selector);
        if (at !== -1) { site.splice(at, 1); }
        render();
    }

    function ensureOverlay() {
        if (overlay) { return overlay; }
        overlay = document.createElement('div');
        overlay.id = '__jawnos_bug_overlay';
        overlay.setAttribute('aria-hidden', 'true');
        overlay.style.cssText = 'position:fixed;top:0;right:0;bottom:0;' +
            'left:0;z-index:2147483647;background:transparent;' +
            'cursor:crosshair;margin:0;padding:0;border:0;';
        overlay.addEventListener('mousemove', onMove, true);
        overlay.addEventListener('click', onClick, true);
        overlay.addEventListener('wheel', onWheel, {passive: false});
        document.documentElement.appendChild(overlay);
        return overlay;
    }

    function underPoint(x, y) {
        var list = [];
        try { list = document.elementsFromPoint(x, y) || []; } catch (e) {}
        for (var i = 0; i < list.length; i++) {
            var el = list[i];
            if (el === overlay || el.id === STYLE_ID) { continue; }
            return el;
        }
        // Older WebKit has no elementsFromPoint; drop the overlay out of hit
        // testing for the one lookup.
        var was = null;
        try {
            if (overlay) {
                was = overlay.style.pointerEvents;
                overlay.style.pointerEvents = 'none';
            }
        } catch (e) {}
        var found = null;
        try { found = document.elementFromPoint(x, y); } catch (e) {}
        try {
            if (overlay) { overlay.style.pointerEvents = was || ''; }
        } catch (e) {}
        if (found && found.id === STYLE_ID) { return null; }
        return found;
    }

    function restore() {
        if (hovered && savedOutline !== null) {
            hovered.style.outline = savedOutline;
            hovered.style.outlineOffset = savedOffset;
        }
        hovered = null;
        savedOutline = null;
        savedOffset = null;
    }

    function highlight(el) {
        if (hovered === el) { return; }
        restore();
        if (!el || !el.style) { return; }
        hovered = el;
        savedOutline = el.style.outline;
        savedOffset = el.style.outlineOffset;
        el.style.outline = '2px solid #ffcc00';
        el.style.outlineOffset = '-2px';
    }

    function onMove(ev) {
        if (!armed) { return; }
        var el = underPoint(ev.clientX, ev.clientY);
        highlight(el ? targetFor(el) : null);
    }

    function onClick(ev) {
        if (!armed) { return; }
        ev.preventDefault();
        ev.stopPropagation();
        if (ev.stopImmediatePropagation) { ev.stopImmediatePropagation(); }
        var el = underPoint(ev.clientX, ev.clientY);
        if (!el || el.nodeType !== 1) { return; }
        var target = targetFor(el);
        var selector = classSelector(target) || selectorFor(target);
        if (!selector) { return; }
        add(selector);
        restore();
        post({action: 'block', selector: selector,
              url: location.href, title: document.title || ''});
    }

    function onWheel(ev) {
        // The overlay is above the page, so it must forward the wheel or the
        // person cannot scroll to the thing they want to block.
        try { window.scrollBy(ev.deltaX || 0, ev.deltaY || 0); } catch (e) {}
        ev.preventDefault();
    }

    function onKey(ev) {
        if (armed && ev.key === 'Escape') {
            ev.preventDefault();
            ev.stopPropagation();
            arm(false);
            post({action: 'exit'});
        }
    }

    function setCursor(on) {
        var root = document.documentElement;
        if (!root) { return; }
        if (on) {
            if (savedCursor === null) {
                savedCursor = root.style.cursor || '';
            }
            root.style.cursor = 'crosshair';
        } else if (savedCursor !== null) {
            root.style.cursor = savedCursor;
            savedCursor = null;
        }
    }

    function arm(on) {
        armed = !!on;
        if (armed) {
            ensureOverlay().style.display = 'block';
        } else {
            restore();
            if (overlay) { overlay.style.display = 'none'; }
        }
        setCursor(armed);
    }

    document.addEventListener('keydown', onKey, true);
    window.__jawnosAdblock = {
        apply: apply,
        add: add,
        remove: remove,
        setEnabled: setEnabled,
        arm: arm,
        armed: function () { return armed; },
        selectors: function () { return BASELINE.concat(site); }
    };
    try { render(); } catch (e) {}
})();
"""

_ADBLOCK_JS = _ADBLOCK_JS_TEMPLATE.replace(
    "__JAWNOS_BASELINE__", json.dumps(list(BASELINE_COSMETIC_SELECTORS)))


# --------------------------------------------------------------------------
# Pages the browser draws itself
# --------------------------------------------------------------------------

def _new_tab_html():
    return """<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>New tab</title>
<style>
 html,body{height:100%;margin:0;background:#0a0a0a;color:#ededed;
           font-family:system-ui,sans-serif;}
 .wrap{height:100%;display:flex;flex-direction:column;align-items:center;
       justify-content:center;gap:10px;}
 h1{margin:0;font-size:34px;color:#ffcc00;}
 p{margin:0;opacity:.65;font-size:15px;}
</style></head>
<body><div class="wrap"><h1>JawnOS Browse</h1>
<p>Type an address or a phrase above to begin.</p></div></body></html>"""


def _error_html(uri, message):
    return errorpage.dark_page(message, uri, title="Can't open this page")


# --------------------------------------------------------------------------
# The element picker (measure mode only)
# --------------------------------------------------------------------------

_PICKER_JS = r"""
(function () {
    if (window.__jawnosPicker) { return; }
    var MAX_HTML = 1572864;
    var armed = false;
    var hovered = null;
    var saved = null;
    var savedCursor = null;

    function post(payload) {
        try {
            window.webkit.messageHandlers.jawnos_measure.postMessage(
                JSON.stringify(payload));
            return true;
        } catch (e) {
            return false;
        }
    }

    function cssEscape(value) {
        if (window.CSS && CSS.escape) { return CSS.escape(value); }
        return String(value).replace(/([^a-zA-Z0-9_-])/g, '\\$1');
    }

    function selectorFor(el) {
        if (!el || el.nodeType !== 1) { return ''; }
        if (el.id) {
            var byId = '#' + cssEscape(el.id);
            try {
                if (document.querySelectorAll(byId).length === 1) {
                    return byId;
                }
            } catch (e) {}
        }
        var parts = [];
        var node = el;
        while (node && node.nodeType === 1 &&
               node !== document.documentElement) {
            var tag = node.tagName.toLowerCase();
            var nth = 1;
            var sib = node;
            while (sib && sib.previousElementSibling) {
                sib = sib.previousElementSibling;
                if (sib.tagName === node.tagName) { nth++; }
            }
            parts.unshift(tag + ':nth-of-type(' + nth + ')');
            node = node.parentNode;
        }
        parts.unshift('html');
        return parts.join(' > ');
    }

    function indexOf(selector, el) {
        try {
            var all = document.querySelectorAll(selector);
            for (var i = 0; i < all.length; i++) {
                if (all[i] === el) { return i; }
            }
        } catch (e) {}
        return 0;
    }

    function restore() {
        if (hovered && saved) {
            hovered.style.outline = saved.outline;
            hovered.style.outlineOffset = saved.offset;
        }
        hovered = null;
        saved = null;
    }

    function highlight(el) {
        if (hovered === el) { return; }
        restore();
        hovered = el;
        if (!el || !el.style) { return; }
        saved = { outline: el.style.outline, offset: el.style.outlineOffset };
        el.style.outline = '2px solid #ffcc00';
        el.style.outlineOffset = '1px';
    }

    function onMove(ev) {
        if (!armed) { return; }
        highlight(ev.target);
    }

    function onClick(ev) {
        if (!armed || (ev.button !== undefined && ev.button !== 0)) { return; }
        var el = ev.target;
        if (!el || el.nodeType !== 1) { return; }
        ev.preventDefault();
        ev.stopPropagation();
        if (ev.stopImmediatePropagation) { ev.stopImmediatePropagation(); }

        var selector = selectorFor(el);
        var index = indexOf(selector, el);
        var doc = document.documentElement.outerHTML || '';
        if (doc.length > MAX_HTML) { doc = doc.slice(0, MAX_HTML); }

        armed = false;
        restore();
        setCursor(false);
        var sent = post({
            action: 'pick',
            selector: selector,
            index: index,
            html: doc,
            url: location.href,
            title: document.title || ''
        });
        // A missing handler is not a reason to leave the page unpickable.
        if (!sent) { arm(true); }
    }

    function onKey(ev) {
        if (armed && ev.key === 'Escape') {
            ev.preventDefault();
            ev.stopPropagation();
            arm(false);
        }
    }

    function setCursor(on) {
        if (!document.documentElement) { return; }
        if (on) {
            if (savedCursor === null) {
                savedCursor = document.documentElement.style.cursor || '';
            }
            document.documentElement.style.cursor = 'crosshair';
        } else if (savedCursor !== null) {
            document.documentElement.style.cursor = savedCursor;
            savedCursor = null;
        }
    }

    function arm(on) {
        armed = !!on;
        if (!armed) { restore(); }
        setCursor(armed);
    }

    window.__jawnosPicker = {
        arm: arm,
        armed: function () { return armed; }
    };
    document.addEventListener('mouseover', onMove, true);
    document.addEventListener('click', onClick, true);
    document.addEventListener('keydown', onKey, true);
    if (window.__jawnosMeasureAuto && /^https?:/i.test(location.href)) {
        arm(true);
    }
})();
"""


# --------------------------------------------------------------------------
# Qt page-world plumbing
# --------------------------------------------------------------------------
# Qt injects qwebchannel.js's transport into the main world only. The page
# bridge therefore lives in the main world, and the ad-block picker -- which
# must not be visible to a page -- lives in the isolated UserWorld and reaches
# the bridge through a DOM event. Both directions are validated in Python.

_BROWSE_SHIM_JS = r"""
(function () {
  if (window.__jawnBrowseQtShim) { return; }
  window.__jawnBrowseQtShim = true;
  window.webkit = window.webkit || {};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {};
  window.__jawnBrowseQueue = [];
  window.__jawnBrowsePost = function (name, raw) {
    if (window.__jawnBrowseBridge) {
      try { window.__jawnBrowseBridge.postMessage(name, String(raw)); } catch (e) {}
    } else {
      window.__jawnBrowseQueue.push([name, String(raw)]);
    }
  };
  ['jawnos', 'jawnos_browse', 'jawnos_adblock', 'jawnos_measure']
    .forEach(function (name) {
      window.webkit.messageHandlers[name] = {
        postMessage: function (raw) { window.__jawnBrowsePost(name, raw); }
      };
    });
  document.addEventListener('__jawnos_adblock_message', function (ev) {
    try { window.__jawnBrowsePost('jawnos_adblock', String(ev.detail)); }
    catch (e) {}
  });
  if (typeof QWebChannel !== 'function' || !window.qt ||
      !window.qt.webChannelTransport) { return; }
  try {
    new QWebChannel(window.qt.webChannelTransport, function (channel) {
      window.__jawnBrowseBridge = channel.objects.jawnos;
      var queued = window.__jawnBrowseQueue || [];
      window.__jawnBrowseQueue = [];
      for (var i = 0; i < queued.length; i++) {
        try {
          window.__jawnBrowseBridge.postMessage(queued[i][0], queued[i][1]);
        } catch (e) {}
      }
    });
  } catch (e) {}
})();
"""

_USER_WORLD_SHIM_JS = r"""
(function () {
  if (window.__jawnAdblockShim) { return; }
  window.__jawnAdblockShim = true;
  window.webkit = window.webkit || {};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {};
  window.webkit.messageHandlers.jawnos_adblock = {
    postMessage: function (raw) {
      try {
        document.dispatchEvent(new CustomEvent('__jawnos_adblock_message',
                                               { detail: String(raw) }));
      } catch (e) {}
    }
  };
})();
"""

_MEASURE_AUTO_JS = "window.__jawnosMeasureAuto = true;"


def _webchannel_js():
    """Qt's QWebChannel JavaScript, read from the resource the library ships."""
    if not _QT_OK:
        return ""
    handle = QFile(":/qtwebchannel/qwebchannel.js")
    if not handle.open(QIODevice.ReadOnly):
        return ""
    try:
        return bytes(handle.readAll()).decode("utf-8")
    finally:
        handle.close()


def house_screen_hosts():
    """The origins a Browse page may share its screen with.

    Browse is a real browser, so a public site must never be handed the
    desktop. The house's own Manager is the one page that needs it, and it is
    served from loopback or the host its stored ticket names.
    """
    hosts = {"127.0.0.1", "localhost", "::1"}
    try:
        host = manager_host()
        if host:
            hosts.add(str(host).lower())
    except Exception:
        pass
    return hosts


def grant_media_permissions(page, screen_hosts=None):
    """Grant this page the microphone and camera; deny everything else.

    Qt 6.8 moved web permissions to ``QWebEnginePermission``; older bindings
    use ``QWebEnginePage.featurePermissionRequested``. Both are handled, and
    only capture features are granted -- geolocation, notifications and
    clipboard stay denied. The two screen-capture features are granted only
    when ``screen_hosts`` names the request's origin: a public page in Browse
    cannot borrow the desktop's screen path.
    """
    granted_names = ("MediaAudioCapture", "MediaVideoCapture",
                     "MediaAudioVideoCapture")
    screen_names = ("DesktopVideoCapture", "DesktopAudioVideoCapture")
    screen_hosts = set(screen_hosts or ())
    enum = getattr(QWebEnginePermission, "PermissionType", None) \
        if QWebEnginePermission is not None else None
    if enum is not None and hasattr(page, "permissionRequested"):
        granted = {getattr(enum, name) for name in granted_names
                   if hasattr(enum, name)}
        screen = {getattr(enum, name) for name in screen_names
                  if hasattr(enum, name)}

        def decide(permission):
            try:
                feature = permission.permissionType()
                if feature in screen:
                    if _permission_host(permission.origin()) in screen_hosts:
                        permission.grant()
                    else:
                        permission.deny()
                elif feature in granted:
                    permission.grant()
                else:
                    permission.deny()
            except Exception:
                pass

        page.permissionRequested.connect(decide)
        return

    granted = set()
    for name in granted_names:
        value = getattr(QWebEnginePage.Feature, name, None)
        if value is not None:
            granted.add(value)
    screen = set()
    for name in screen_names:
        value = getattr(QWebEnginePage.Feature, name, None)
        if value is not None:
            screen.add(value)

    def decide_legacy(origin, feature):
        allow = feature in granted
        if feature in screen:
            allow = _permission_host(origin) in screen_hosts
        policy = (QWebEnginePage.PermissionPolicy.PermissionGrantedByUser
                  if allow else
                  QWebEnginePage.PermissionPolicy.PermissionDeniedByUser)
        page.setFeaturePermission(origin, feature, policy)

    page.featurePermissionRequested.connect(decide_legacy)


class _AdInterceptor(_InterceptorBase):
    """Block requests to the baseline ad hosts, third-party only.

    A request from a page on the same registrable domain as the ad host is
    left alone: a person who visits an ad host directly asked for it. The
    interceptor runs on Chromium's IO thread, so it reads the store's flag and
    nothing else.
    """

    def __init__(self, store, parent=None):
        super().__init__(parent)
        self._store = store

    def interceptRequest(self, info):
        try:
            if not self._store.enabled:
                return
            host = (info.requestUrl().host() or "").strip(".").lower()
            if not is_ad_host(host):
                return
            first = (info.firstPartyUrl().host() or "").strip(".").lower()
            if first and (registrable_domain("https://" + first)
                          == registrable_domain("https://" + host)):
                return
            info.block(True)
        except Exception:
            pass


if _QT_OK:
    class _BridgeRelay(QObject):
        """One tab's page -> app channel (QWebChannel object ``jawnos``)."""

        def __init__(self, window, tab, parent=None):
            super().__init__(parent)
            self._window = window
            self._tab = tab

        @Slot(str, str)
        def postMessage(self, name, raw):
            self._window.on_bridge_message(name, raw, self._tab)

    class _Relay(QObject):
        """Carry a worker thread's result onto the GUI thread."""

        deliver = Signal(object)
else:  # pragma: no cover - only without PySide6
    _BridgeRelay = None
    _Relay = None


class BrowsePage(_PageBase):
    """A Chromium page bound to one tab: policy, bridge and window creation."""

    def __init__(self, profile, tab):
        super().__init__(profile, tab)
        self._tab = tab
        self.certificateError.connect(trust.accept_certificate)
        self._configure_settings()
        screen_hosts = house_screen_hosts()
        grant_media_permissions(self, screen_hosts)
        if _allow_screen_capture is not None and QWebEngineSettings is not None:
            _allow_screen_capture(
                self, {"QWebEngineSettings": QWebEngineSettings}, screen_hosts)
        self.loadStarted.connect(self._tab.on_load_started)
        self.loadProgress.connect(self._tab.on_load_progress)
        if hasattr(self, "loadingChanged"):
            self.loadingChanged.connect(self._tab.on_loading_changed)
        else:  # pragma: no cover - Qt older than 6.5
            self.loadFinished.connect(self._tab.on_load_finished)
        self.urlChanged.connect(self._tab.on_url_changed)
        self.titleChanged.connect(self._tab.on_title_changed)
        self.iconChanged.connect(self._tab.on_icon_changed)
        self.fullScreenRequested.connect(self._tab.on_fullscreen_request)
        if hasattr(self, "recentlyAudibleChanged"):
            self.recentlyAudibleChanged.connect(self._tab.on_audible)
        self._install_bridge()

    def _configure_settings(self):
        settings = self.settings()
        wanted = (
            ("JavascriptEnabled", True),
            # A page's window.open becomes a tab in this window (the tab is
            # the containment: we never create a top-level window for it).
            ("JavascriptCanOpenWindows", True),
            ("JavascriptCanAccessClipboard", False),
            ("JavascriptCanPaste", False),
            ("PlaybackRequiresUserGesture", False),
            ("FullScreenSupportEnabled", True),
            ("LocalStorageEnabled", True),
            ("PluginsEnabled", False),
            ("PdfViewerEnabled", True),
            ("WebGLEnabled", True),
            ("Accelerated2dCanvasEnabled", True),
            ("ScrollAnimatorEnabled", True),
            ("DnsPrefetchEnabled", True),
            # Qt's own error page would replace the house's explanation.
            ("ErrorPageEnabled", False),
            ("AllowWindowActivationFromJavaScript", False),
            ("HyperlinkAuditingEnabled", False),
        )
        for name, value in wanted:
            attr = getattr(QWebEngineSettings.WebAttribute, name, None)
            if attr is None:
                continue
            try:
                settings.setAttribute(attr, value)
            except Exception:
                pass

    def _install_bridge(self):
        if QWebChannel is None:
            LOG.warning("QtWebChannel is missing; the Browse bridge is inert")
            return
        channel = QWebChannel(self)
        handler = _BridgeRelay(self._tab.window, self._tab, self)
        channel.registerObject("jawnos", handler)
        self.setWebChannel(channel)
        self._jawn_channel = channel
        self._jawn_handler = handler

    def createWindow(self, _window_type):
        """A popup or ``target=_blank`` becomes a tab in this same window.

        Returning a page (rather than None or a new top-level view) makes Qt
        load the requested URL into the tab we just created.
        """
        tab = self._tab.window.new_tab(uri=None, placeholder=False, switch=True)
        return tab.page if tab is not None else None

    def acceptNavigationRequest(self, url, nav_type, is_main_frame):
        return self._tab.window.accept_navigation(
            self._tab, url, nav_type, is_main_frame)


class BrowseView(_ViewBase):
    """The view, with Escape left to the page unless the window needs it."""

    def __init__(self, window):
        super().__init__()
        self._window = window

    def keyPressEvent(self, event):
        if self._window.handle_escape():
            event.accept()
            return
        super().keyPressEvent(event)


class AddressEntry(QLineEdit):
    """The address bar; Escape behaves like the window's Escape."""

    def __init__(self, window):
        super().__init__()
        self._window = window

    def keyPressEvent(self, event):
        if event.key() == Qt.Key.Key_Escape and self._window.handle_escape():
            event.accept()
            return
        super().keyPressEvent(event)


# --------------------------------------------------------------------------
# Widgets
# --------------------------------------------------------------------------

class BrowserTab(_WidgetBase):
    """One browser tab: a WebEngine view, its page, and its state."""

    def __init__(self, window):
        super().__init__()
        self.window = window
        self.internal = False
        self.error_page = False
        self.page = BrowsePage(window.profile, self)
        self.view = BrowseView(window)
        self.view.setPage(self.page)
        black_page(self.page, self.view)
        layout = QVBoxLayout(self)
        layout.setContentsMargins(0, 0, 0, 0)
        layout.addWidget(self.view)

    # ---- loading ---------------------------------------------------------

    def load_uri(self, uri):
        self.internal = False
        self.error_page = False
        self.view.setUrl(QUrl(uri))

    def show_placeholder(self):
        self.internal = True
        self.error_page = False
        self.view.setHtml(_new_tab_html())

    def show_error(self, uri, message):
        self.internal = True
        self.error_page = True
        # No base URL: the error page keeps about:blank, so internal/error
        # state cannot be mistaken for a real navigation, exactly as the
        # WebKit window's load_html(html, None) behaved. The Try again link
        # in the page is absolute.
        self.view.setHtml(_error_html(uri, message))

    def current_title(self):
        try:
            title = self.page.title() or ""
        except Exception:
            title = ""
        if title:
            return title
        try:
            uri = self.page.url().toString()
        except Exception:
            uri = ""
        host = urllib.parse.urlsplit(uri).hostname or ""
        return host or "New tab"

    def update_label(self):
        title = self.current_title()
        self.window.set_tab_label(self, title)

    # ---- page signals ----------------------------------------------------

    def on_load_started(self):
        self.window.on_load_started(self)

    def on_load_progress(self, percent):
        self.window.on_load_progress(self, percent)

    def on_loading_changed(self, info):
        try:
            status = info.status()
        except Exception:
            return
        names = QWebEngineLoadingInfoLoadStatus
        if status == names.get("started"):
            self.on_load_started()
        elif status == names.get("succeeded"):
            self.window.on_load_succeeded(self)
        elif status == names.get("failed"):
            self.window.on_load_failed(
                self, info.url().toString(),
                info.errorString() or "The page could not be loaded.")
        elif status == names.get("stopped"):
            self.window.on_load_stopped(self)

    def on_load_finished(self, ok):  # pragma: no cover - Qt older than 6.5
        if ok:
            self.window.on_load_succeeded(self)
        else:
            self.window.on_load_failed(
                self, self.page.url().toString(),
                "The page could not be loaded.")

    def on_url_changed(self, url):
        uri = url.toString()
        if uri and not uri.startswith(("about:", "data:")):
            self.internal = False
            self.error_page = False
        self.window.on_url_changed(self)

    def on_title_changed(self, _title):
        if not self.internal:
            self.update_label()
        self.window.on_title_changed(self)

    def on_icon_changed(self, icon):
        self.window.on_icon_changed(self, icon)

    def on_fullscreen_request(self, request):
        self.window.on_fullscreen_request(request)

    def on_audible(self, on):
        self.window.set_engine_audio(self, bool(on))


# Map the Qt 6.5+ loading status enum by name once, so a binding that renames
# the members still works (the numeric ordering is documented as stable, but
# the names are easier to read and check).
if _QT_OK:
    try:
        from PySide6.QtWebEngineCore import QWebEngineLoadingInfo

        _status = QWebEngineLoadingInfo.LoadStatus
        QWebEngineLoadingInfoLoadStatus = {
            "started": _status.LoadStartedStatus,
            "succeeded": _status.LoadSucceededStatus,
            "failed": _status.LoadFailedStatus,
            "stopped": _status.LoadStoppedStatus,
        }
    except Exception:  # pragma: no cover - Qt older than 6.5
        QWebEngineLoadingInfoLoadStatus = {}
else:  # pragma: no cover
    QWebEngineLoadingInfoLoadStatus = {}


class BrowserWindow(_MainWindowBase):
    """The native browse window."""

    def __init__(self, args, check=False):
        super().__init__()
        self.setWindowTitle("JawnOS Browse")
        self.resize(1200, 850)
        self.args = args
        self.check_mode = check
        self.mode = "measure" if args.mode == "measure" else "browse"
        self.app = (args.app or "")[:200]
        self.uuid = (args.uuid or "")[:200]
        self.manager = args.manager or ""
        self._closing = False
        self._downloads = set()
        self._bug_tab = None
        self._chrome_before_page_fullscreen = None
        self._media = {}
        self._engine_audio = {}
        self._control_queue = queue.Queue()
        self._control_server = None
        self._control_timer = None
        self._last_controls = []

        # Browse is its own process, so the shell's module state is not here.
        # Read the same settings, unless a caller already named a tree.
        if trust.tree() is None:
            try:
                trust.set_tree(core.load_settings().get("jawn_dir"))
            except Exception:
                pass

        self.data_dir = browser_data_dir()
        try:
            os.makedirs(self.data_dir, exist_ok=True)
        except OSError as exc:
            LOG.warning("could not create the browse data directory: %s", exc)
        self.history = History(os.path.join(self.data_dir, "history.jsonl"))
        self.adblock = AdBlockStore(
            os.path.join(self.data_dir, ADBLOCK_FILE), logger=LOG)
        self.client = BrowseClient(manager=self.manager, logger=LOG)
        self.usage = SiteUsage(self.client, logger=LOG)

        self._inhibitor = keepawake.ScreensaverInhibitor()

        self.profile = self._build_profile()
        self._install_profile_scripts()
        self._build_ui()

        self._relay = _Relay(self)
        self._relay.deliver.connect(self._deliver)

        self._flush_timer = QTimer(self)
        self._flush_timer.setInterval(FLUSH_SECONDS * 1000)
        self._flush_timer.timeout.connect(self._on_flush_timer)
        self._flush_timer.start()

        app = QApplication.instance()
        if app is not None:
            try:
                app.applicationStateChanged.connect(self._on_app_state)
            except Exception:
                pass

        uri = None
        if not check:
            uri = normalise_url(args.url)
        tab = self.new_tab(uri=uri, placeholder=uri is None and not check,
                           switch=True)
        if not check:
            if uri is None and (args.url or "").strip():
                self._set_status("Enter an http or https address.")
            if tab is not None and uri is None:
                self.url_entry.setFocus()
        QTimer.singleShot(0, self._sync_site)

    # ---- construction ----------------------------------------------------

    def _build_profile(self):
        """Attach this window's interceptor and download hook to the profile.

        The profile itself belongs to the process (see
        :func:`browser_profile`); Browse runs one window per process, so the
        first window supplies the per-window wiring.
        """
        profile = browser_profile()
        self._interceptor = _AdInterceptor(self.adblock, profile)
        try:
            profile.setUrlRequestInterceptor(self._interceptor)
        except Exception:
            LOG.exception("could not install the ad-request interceptor")
        try:
            profile.downloadRequested.connect(self.on_download_requested)
        except Exception:
            LOG.exception("could not watch for downloads")
        return profile

    def _profile_script(self, source, name, point, world=None):
        script = QWebEngineScript()
        script.setName(name)
        script.setSourceCode(source)
        try:
            script.setInjectionPoint(point)
            if world is not None:
                script.setWorldId(world)
        except Exception:
            script.setInjectionPoint(QWebEngineScript.InjectionPoint.DocumentReady)
        script.setRunsOnSubFrames(False)
        self.profile.scripts().insert(script)

    def _install_profile_scripts(self):
        creation = QWebEngineScript.InjectionPoint.DocumentCreation
        ready = QWebEngineScript.InjectionPoint.DocumentReady
        main = QWebEngineScript.ScriptWorldId.MainWorld
        user = QWebEngineScript.ScriptWorldId.UserWorld

        source = ""
        channel_js = _webchannel_js()
        if channel_js:
            source += channel_js + "\n"
        source += _BROWSE_SHIM_JS + "\n" + bridge.BROWSE_BRIDGE_JS
        self._profile_script(source, "jawnos-browse-bridge", creation, main)
        self._profile_script(bridge.MEDIA_MONITOR_JS,
                             "jawnos-browse-media", ready, main)

        # The picker API is isolated from the page (UserWorld). Its messages
        # cross to the main world as a DOM event, which the bridge forwards.
        self._profile_script(_USER_WORLD_SHIM_JS + "\n" + _ADBLOCK_JS,
                             "jawnos-browse-adblock", ready, user)

        if self.mode == "measure":
            self._profile_script(_MEASURE_AUTO_JS, "jawnos-browse-measure-flag",
                                 creation, main)
            self._profile_script(_PICKER_JS, "jawnos-browse-picker", ready,
                                 main)

    def _build_ui(self):
        self.toolbar = QToolBar("Browse", self)
        self.toolbar.setMovable(False)
        self.toolbar.setFloatable(False)
        self.addToolBar(Qt.ToolBarArea.TopToolBarArea, self.toolbar)

        self.back_button = self._tool_button(
            "go-previous", "Back", "Back", self.go_back)
        self.forward_button = self._tool_button(
            "go-next", "Forward", "Forward", self.go_forward)
        self.reload_button = self._tool_button(
            "view-refresh", "Reload", "Reload", self.reload_or_stop)
        self.home_button = self._tool_button(
            "go-home", "Home", "Home", self.go_home)
        for button in (self.back_button, self.forward_button,
                       self.reload_button, self.home_button):
            self.toolbar.addWidget(button)

        self.url_entry = AddressEntry(self)
        self.url_entry.setPlaceholderText("Enter an address or search")
        self.url_entry.setClearButtonEnabled(True)
        self.url_entry.returnPressed.connect(self.on_url_activate)
        self.toolbar.addWidget(self.url_entry)

        self.new_tab_button = self._tool_button(
            "tab-new", "+", "New tab", lambda: self.new_tab())
        self.find_button = self._tool_button(
            "edit-find", "Find", "Find in page (Ctrl+F)", self.open_find)
        self.history_button = QToolButton()
        self.history_button.setToolTip("History")
        self.history_button.setPopupMode(QToolButton.ToolButtonPopupMode.InstantPopup)
        icon = QIcon.fromTheme("document-open-recent")
        if not icon.isNull():
            self.history_button.setIcon(icon)
        else:
            self.history_button.setText("History")
        self.history_menu = QMenu(self)
        self.history_menu.aboutToShow.connect(self.reload_history_menu)
        self.history_button.setMenu(self.history_menu)
        for button in (self.new_tab_button, self.find_button):
            self.toolbar.addWidget(button)
        self.toolbar.addWidget(self.history_button)

        self.find_bar = self._build_find_bar()

        self.tabs = QTabWidget()
        self.tabs.setTabsClosable(True)
        self.tabs.setMovable(True)
        self.tabs.setDocumentMode(True)
        self.tabs.currentChanged.connect(self.on_switch_page)
        self.tabs.tabCloseRequested.connect(self.on_tab_close_requested)

        # The bug controls sit at the end of the tab row, where the person is
        # already looking when a page misbehaves.
        self.bug_button = QToolButton()
        self.bug_button.setCheckable(True)
        self.bug_button.setToolTip("Block page elements (bug mode)")
        bug_icon = QIcon(os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
            "icons", "jawnos-bug.svg"))
        if not bug_icon.isNull():
            self.bug_button.setIcon(bug_icon)
        else:
            self.bug_button.setText("Bug")
        self.bug_button.toggled.connect(self.on_bug_toggled)

        self.block_list_button = QToolButton()
        self.block_list_button.setToolTip("Blocked elements on this site")
        self.block_list_button.setPopupMode(
            QToolButton.ToolButtonPopupMode.InstantPopup)
        list_icon = QIcon.fromTheme("view-list")
        if not list_icon.isNull():
            self.block_list_button.setIcon(list_icon)
        else:
            self.block_list_button.setText("Blocked")
        self.block_list_menu = QMenu(self)
        self.block_list_menu.aboutToShow.connect(self.reload_block_list)
        self.block_list_button.setMenu(self.block_list_menu)

        tab_actions = QWidget()
        tab_actions_layout = QHBoxLayout(tab_actions)
        tab_actions_layout.setContentsMargins(0, 0, 0, 0)
        tab_actions_layout.setSpacing(2)
        tab_actions_layout.addWidget(self.bug_button)
        tab_actions_layout.addWidget(self.block_list_button)
        self.tabs.setCornerWidget(tab_actions, Qt.Corner.TopRightCorner)
        tab_actions.setVisible(self.mode != "measure")

        central = QWidget()
        layout = QVBoxLayout(central)
        layout.setContentsMargins(0, 0, 0, 0)
        layout.setSpacing(0)
        layout.addWidget(self.find_bar)
        layout.addWidget(self.tabs)
        self.setCentralWidget(central)

        status = QStatusBar(self)
        self.status_label = QLabel("")
        self.progress_bar = QProgressBar()
        self.progress_bar.setMaximumWidth(170)
        self.progress_bar.setVisible(False)
        status.addWidget(self.status_label, 1)
        status.addPermanentWidget(self.progress_bar)
        self.setStatusBar(status)

        self._install_shortcuts()

    def _tool_button(self, icon_name, fallback, tooltip, callback):
        button = QToolButton()
        button.setToolTip(tooltip)
        button.setAutoRaise(True)
        icon = QIcon.fromTheme(icon_name)
        if not icon.isNull():
            button.setIcon(icon)
        else:
            button.setText(fallback)
        button.clicked.connect(lambda *_: callback())
        return button

    def _build_find_bar(self):
        bar = QWidget()
        layout = QHBoxLayout(bar)
        layout.setContentsMargins(4, 4, 4, 4)
        layout.setSpacing(6)
        self.find_entry = QLineEdit()
        self.find_entry.setPlaceholderText("Find in page")
        self.find_entry.setClearButtonEnabled(True)
        self.find_entry.textChanged.connect(self.on_find_changed)
        self.find_entry.returnPressed.connect(self.find_next)
        layout.addWidget(self.find_entry, 1)
        layout.addWidget(self._tool_button(
            "go-up", "Previous", "Previous match", self.find_previous))
        layout.addWidget(self._tool_button(
            "go-down", "Next", "Next match", self.find_next))
        layout.addWidget(self._tool_button(
            "window-close", "Close", "Close find", self.close_find))
        bar.setVisible(False)
        return bar

    def _install_shortcuts(self):
        pairs = (
            ("Ctrl+L", self.focus_address),
            ("Ctrl+T", lambda: self.new_tab()),
            ("Ctrl+W", self.close_current_tab),
            ("Ctrl+F", self.open_find),
            ("Ctrl+G", self.find_next),
            ("Ctrl+Shift+G", self.find_previous),
            ("F5", self.reload_or_stop),
            ("Ctrl+R", self.reload_or_stop),
            ("Alt+Left", self.go_back),
            ("Alt+Right", self.go_forward),
            ("Alt+Home", self.go_home),
        )
        for sequence, callback in pairs:
            shortcut = QShortcut(QKeySequence(sequence), self)
            shortcut.setContext(Qt.ShortcutContext.WindowShortcut)
            shortcut.activated.connect(lambda cb=callback: cb())

    # ---- blocking --------------------------------------------------------

    def on_bug_toggled(self, checked):
        if checked and not self.adblock.enabled:
            self.bug_button.setChecked(False)
            self._set_status("Turn ad blocking on first.")
            return
        if checked:
            self._bug_tab = self.current_tab()
            self._apply_adblock(self._bug_tab)
            self._arm_bug_picker(self._bug_tab, True)
            self._set_status(
                "Bug mode: tap what you do not want to see. Esc to stop.")
        else:
            self._arm_bug_picker(self._bug_tab or self.current_tab(), False)
            self._bug_tab = None
            self._set_status("")

    def _arm_bug_picker(self, tab, on):
        if not isinstance(tab, BrowserTab):
            return
        script = ("window.__jawnosAdblock && window.__jawnosAdblock.arm(%s);"
                  % ("true" if on else "false"))
        self._run_in_user_world(tab.page, script)

    def _apply_adblock(self, tab):
        """Push the site's saved selectors and the on/off state into a tab."""
        if not isinstance(tab, BrowserTab):
            return
        uri = self._tab_uri(tab)
        selectors = self.adblock.site_selectors(uri) if uri else []
        script = (
            "(function(){var a=window.__jawnosAdblock;if(!a){return;}"
            "a.setEnabled(%s);a.apply(%s);})()"
            % ("true" if self.adblock.enabled else "false",
               json.dumps(selectors, ensure_ascii=True)))
        self._run_in_user_world(tab.page, script)

    def _run_in_user_world(self, page, script):
        try:
            page.runJavaScript(
                script, QWebEngineScript.ScriptWorldId.UserWorld)
        except TypeError:  # pragma: no cover - Qt without a world argument
            try:
                page.runJavaScript(script)
            except Exception:
                pass
        except Exception:
            pass

    def on_adblock_message(self, raw, tab):
        if not raw or len(raw) > 4096:
            return
        try:
            payload = json.loads(raw)
        except (ValueError, TypeError):
            return
        if not isinstance(payload, dict) or self.mode != "browse":
            return
        action = payload.get("action")
        if action == "exit":
            if self.bug_button.isChecked():
                self.bug_button.setChecked(False)
            return
        if action != "block" or not self.bug_button.isChecked():
            return
        selector = _valid_selector(payload.get("selector"))
        if not selector:
            return
        if tab is None:
            tab = self.current_tab()
        if tab is None:
            return
        uri = self._tab_uri(tab)
        if not uri.startswith(("http://", "https://")):
            return
        # Key on the page's own URI, never on the message's ``url``: a page
        # can lie in the payload, and the handler writes a persistent list.
        selectors = self.adblock.add(uri, selector)
        if selectors is None:
            self._set_status("That element could not be blocked.")
            return
        self._set_status("Blocked %d element%s on %s." % (
            len(selectors), "" if len(selectors) == 1 else "s",
            registrable_domain(uri)))

    def on_block_remove(self, selector):
        tab = self.current_tab()
        uri = self._tab_uri(tab)
        if not uri:
            return
        selectors = self.adblock.remove(uri, selector)
        if selectors is None:
            return
        self._apply_adblock(tab)
        self.reload_block_list()
        self._set_status("No longer blocking that element.")

    def on_block_clear(self):
        tab = self.current_tab()
        uri = self._tab_uri(tab)
        if not uri:
            return
        selectors = self.adblock.clear(uri)
        if selectors is None:
            return
        self._apply_adblock(tab)
        self.reload_block_list()
        self._set_status("Cleared this site's blocked elements.")

    def on_block_enabled(self, enabled):
        enabled = bool(enabled)
        if enabled == self.adblock.enabled:
            return
        self.adblock.set_enabled(enabled)
        for index in range(self.tabs.count()):
            tab = self.tabs.widget(index)
            if isinstance(tab, BrowserTab):
                self._apply_adblock(tab)
        if not enabled and self.bug_button.isChecked():
            self.bug_button.setChecked(False)
        self._set_status("Ad blocking on." if enabled else "Ad blocking off.")

    def reload_block_list(self):
        menu = self.block_list_menu
        menu.clear()
        enabling = menu.addAction("Block ads")
        enabling.setCheckable(True)
        enabling.blockSignals(True)
        enabling.setChecked(self.adblock.enabled)
        enabling.blockSignals(False)
        enabling.toggled.connect(self.on_block_enabled)
        menu.addSeparator()

        tab = self.current_tab()
        uri = self._tab_uri(tab)
        domain = registrable_domain(uri) if uri else ""
        heading = menu.addAction(domain or "No site open")
        heading.setEnabled(False)
        selectors = self.adblock.site_selectors(uri) if domain else []
        if not selectors:
            empty = menu.addAction(
                "Nothing blocked on this site yet. Turn on bug mode, then tap "
                "what you do not want to see.")
            empty.setEnabled(False)
            return
        for selector in selectors:
            action = menu.addAction("Stop blocking %s" % selector)
            action.setToolTip(selector)
            action.triggered.connect(
                lambda *_a, s=selector: self.on_block_remove(s))
        menu.addSeparator()
        clear = menu.addAction("Clear this site")
        clear.triggered.connect(lambda *_: self.on_block_clear())

    # ---- tabs ------------------------------------------------------------

    def current_tab(self):
        widget = self.tabs.currentWidget()
        return widget if isinstance(widget, BrowserTab) else None

    def _tab_index(self, tab):
        return self.tabs.indexOf(tab)

    def new_tab(self, uri=None, placeholder=True, switch=True):
        tab = BrowserTab(self)
        index = self.tabs.addTab(tab, "New tab")
        self.tabs.setTabToolTip(index, "New tab")
        if switch:
            self.tabs.setCurrentIndex(index)
        if uri:
            self._navigate(uri, tab)
        elif placeholder:
            tab.show_placeholder()
        if switch and not self.check_mode and placeholder and not uri:
            self.url_entry.setFocus()
        self._sync_toolbar()
        self._update_url_bar(tab, force=True)
        return tab

    def close_tab(self, tab):
        if self._closing:
            return
        index = self._tab_index(tab)
        if index < 0:
            return
        if self.tabs.count() <= 1:
            self.close()
            return
        try:
            tab.view.stop()
        except Exception:
            pass
        self._media.pop(id(tab), None)
        self._engine_audio.pop(id(tab), None)
        self.tabs.removeTab(index)
        if self._bug_tab is tab:
            self._bug_tab = None
        tab.deleteLater()
        self._reconcile_media()
        self._sync_site()
        self._sync_toolbar()

    def on_tab_close_requested(self, index):
        tab = self.tabs.widget(index)
        if isinstance(tab, BrowserTab):
            self.close_tab(tab)

    def close_current_tab(self):
        tab = self.current_tab()
        if tab is not None:
            self.close_tab(tab)

    def set_tab_label(self, tab, title):
        index = self._tab_index(tab)
        if index < 0:
            return
        self.tabs.setTabText(index, (title or "New tab")[:60])
        self.tabs.setTabToolTip(index, title or "")

    def on_icon_changed(self, tab, icon):
        index = self._tab_index(tab)
        if index >= 0 and icon is not None and not icon.isNull():
            self.tabs.setTabIcon(index, icon)

    # ---- navigation ------------------------------------------------------

    def _navigate(self, uri, tab=None):
        tab = tab or self.current_tab()
        if tab is None:
            return False
        parsed = urllib.parse.urlsplit(uri or "")
        if parsed.scheme.lower() not in ("http", "https") or not parsed.netloc:
            self._set_status("Only http and https addresses can be opened.")
            return False
        if blocked_host(uri) and not allow_private():
            tab.show_error(
                uri,
                "Browse will not open this address because it is on a private "
                "network (loopback, link-local, or another local range).")
            self._set_status("Blocked a private-network address.")
            return False
        tab.load_uri(uri)
        return True

    def accept_navigation(self, tab, url, nav_type, is_main_frame):
        """Policy for every navigation request the engine asks about."""
        uri = url.toString()
        scheme = (url.scheme() or "").lower()
        if not uri or uri == "about:blank":
            return True
        if scheme in ("http", "https"):
            if blocked_host(uri) and not allow_private():
                if is_main_frame:
                    tab.show_error(
                        uri,
                        "Browse will not open this address because it is on a "
                        "private network (loopback, link-local, or another "
                        "local range).")
                self._set_status("Blocked a private-network address.")
                return False
            return True
        if scheme in ("about", "data", "blob"):
            return True
        if scheme == "file":
            self._set_status("Browse does not open local files.")
            return False
        if scheme in EXTERNAL_SCHEMES \
                and nav_type == QWebEnginePage.NavigationType.NavigationTypeLinkClicked:
            self._launch_external(uri)
            return False
        self._set_status("Browse does not open this kind of link.")
        return False

    def on_url_activate(self):
        uri = address_url(self.url_entry.text())
        if not uri:
            self._set_status("Enter an address like example.com.")
            return
        self._navigate(uri)

    def focus_address(self):
        self.url_entry.setFocus()
        self.url_entry.selectAll()

    def go_back(self):
        tab = self.current_tab()
        if tab is None:
            return
        history = tab.page.history()
        if history.canGoBack():
            history.back()

    def go_forward(self):
        tab = self.current_tab()
        if tab is None:
            return
        history = tab.page.history()
        if history.canGoForward():
            history.forward()

    def reload_or_stop(self):
        tab = self.current_tab()
        if tab is None:
            return
        if tab.page.isLoading():
            tab.view.stop()
        else:
            tab.view.reload()

    def go_home(self):
        tab = self.current_tab()
        if tab is None:
            tab = self.new_tab()
        if tab is not None:
            tab.show_placeholder()
            self._update_url_bar(tab, force=True)
            self.url_entry.setFocus()

    def _sync_toolbar(self):
        tab = self.current_tab()
        if tab is None:
            self.back_button.setEnabled(False)
            self.forward_button.setEnabled(False)
            self._set_loading(False)
            if getattr(self, "bug_button", None):
                self.bug_button.setEnabled(False)
                self.block_list_button.setEnabled(False)
            return
        history = tab.page.history()
        self.back_button.setEnabled(history.canGoBack())
        self.forward_button.setEnabled(history.canGoForward())
        self._set_loading(tab.page.isLoading())
        if getattr(self, "bug_button", None):
            self.bug_button.setEnabled(True)
            self.block_list_button.setEnabled(True)
        self._update_url_bar(tab)

    def _set_loading(self, loading):
        icon = QIcon.fromTheme("process-stop" if loading else "view-refresh")
        if icon.isNull():
            self.reload_button.setIcon(QIcon())
            self.reload_button.setText("Stop" if loading else "Reload")
        else:
            self.reload_button.setIcon(icon)
            self.reload_button.setText("")
        self.reload_button.setToolTip("Stop" if loading else "Reload")

    def _update_url_bar(self, tab, force=False):
        if tab is None:
            return
        uri = self._tab_uri(tab)
        if tab.internal and (not uri or uri.startswith(("about:", "data:"))):
            text = ""
        else:
            text = uri
        if force or not self.url_entry.hasFocus():
            self.url_entry.setText(text)
            self.url_entry.setCursorPosition(len(text))

    def _tab_uri(self, tab):
        if not isinstance(tab, BrowserTab):
            return ""
        try:
            return tab.page.url().toString() or ""
        except Exception:
            return ""

    def _sync_site(self):
        if self._closing:
            return
        tab = self.current_tab()
        try:
            active = bool(self.isActiveWindow())
        except Exception:
            active = False
        if not active or tab is None:
            self.usage.idle()
            return
        uri = self._tab_uri(tab)
        if tab.internal or not uri.startswith(("http://", "https://")):
            self.usage.idle()
            return
        if blocked_host(uri) and not allow_private():
            self.usage.idle()
            return
        key = registrable_domain(uri)
        if not key:
            self.usage.idle()
            return
        try:
            title = tab.page.title() or ""
        except Exception:
            title = ""
        self.usage.visit(key, uri, title)

    # ---- page signals ----------------------------------------------------

    def on_load_started(self, tab):
        if tab is self.current_tab():
            self._set_loading(True)
            self._sync_toolbar()

    def on_load_progress(self, tab, percent):
        if tab is not self.current_tab():
            return
        if 0 <= percent < 100:
            self.progress_bar.setValue(int(percent))
            self.progress_bar.setVisible(True)
        else:
            self.progress_bar.setVisible(False)

    def on_load_succeeded(self, tab):
        tab.update_label()
        self._apply_adblock(tab)
        if tab is self.current_tab() and not tab.internal \
                and self.bug_button.isChecked():
            self._arm_bug_picker(tab, True)
        if tab is self.current_tab():
            self.setWindowTitle("%s — JawnOS Browse" % tab.current_title())
            self._sync_toolbar()
            self._set_status("")
            self._sync_site()
            self.progress_bar.setVisible(False)
        uri = self._tab_uri(tab)
        if not tab.internal and not tab.error_page \
                and uri.startswith(("http://", "https://")):
            try:
                title = tab.page.title() or ""
            except Exception:
                title = ""
            self.history.add(uri, title)
        # A measure window re-arms itself through the injected start script,
        # but the first about:blank page never gets the flag. Arm only a real
        # page that finished loading.
        if self.mode == "measure" and tab is self.current_tab() \
                and not tab.internal \
                and uri.startswith(("http://", "https://")):
            self._arm_picker()

    def on_load_failed(self, tab, failing_uri, message):
        if failing_uri.startswith(("about:", "data:")):
            return
        if blocked_host(failing_uri) and not allow_private():
            message = ("Browse will not open this address because it is on a "
                       "private network (loopback, link-local, or another "
                       "local range).")
        tab.show_error(failing_uri, message)
        if tab is self.current_tab():
            self._set_status(message)
            self.progress_bar.setVisible(False)
            self._sync_toolbar()
        self._sync_site()

    def on_load_stopped(self, tab):
        if tab is self.current_tab():
            self._set_loading(False)
            self.progress_bar.setVisible(False)
            self._sync_toolbar()

    def on_url_changed(self, tab):
        if tab is self.current_tab():
            self._update_url_bar(tab)
            self._sync_toolbar()
            self._sync_site()
        if not tab.internal:
            tab.update_label()

    def on_title_changed(self, tab):
        if tab is self.current_tab():
            self.setWindowTitle("%s — JawnOS Browse" % tab.current_title())
            self._sync_site()

    def on_switch_page(self, _index):
        tab = self.current_tab()
        if tab is None:
            return
        if getattr(self, "bug_button", None) and self.bug_button.isChecked():
            self._apply_adblock(tab)
            if not tab.internal:
                self._arm_bug_picker(tab, True)
            self._bug_tab = tab
        self._update_url_bar(tab, force=True)
        self._sync_toolbar()
        self.setWindowTitle("%s — JawnOS Browse" % tab.current_title())
        self._sync_site()
        if self.find_bar.isVisible():
            self.on_find_changed(self.find_entry.text())

    # ---- history ---------------------------------------------------------

    def on_history_row(self, uri):
        if uri:
            self._navigate(uri)

    def reload_history_menu(self):
        menu = self.history_menu
        menu.clear()
        entries = self.history.recent(100)
        if not entries:
            empty = menu.addAction("No history yet")
            empty.setEnabled(False)
            return
        for entry in entries:
            title = entry.get("title") or entry.get("url") or ""
            url = entry.get("url") or ""
            action = menu.addAction(
                "%s — %s" % (title[:70], url[:90]))
            action.setToolTip(url)
            action.triggered.connect(
                lambda *_a, u=url: self.on_history_row(u))

    # ---- find ------------------------------------------------------------

    def _find(self, text, backwards=False):
        tab = self.current_tab()
        if tab is None:
            return
        flags = QWebEnginePage.FindFlag(0)
        if backwards:
            flags |= QWebEnginePage.FindFlag.FindBackward
        try:
            tab.page.findText(text or "", flags)
        except Exception:
            pass

    def on_find_changed(self, text):
        self._find(text)

    def on_find_next(self):
        self._find(self.find_entry.text())

    def find_next(self):
        self._find(self.find_entry.text())

    def find_previous(self):
        self._find(self.find_entry.text(), backwards=True)

    def open_find(self):
        self.find_bar.setVisible(True)
        self.find_entry.setFocus()
        self.find_entry.selectAll()

    def close_find(self):
        self.find_bar.setVisible(False)
        self.find_entry.setText("")
        self._find("")

    # ---- keyboard --------------------------------------------------------

    def handle_escape(self):
        """The behaviour the GTK window gave Escape, or False to pass it on."""
        if getattr(self, "bug_button", None) and self.bug_button.isChecked():
            self.bug_button.setChecked(False)
            return True
        if self.find_bar.isVisible():
            self.close_find()
            return True
        tab = self.current_tab()
        if tab is not None and tab.page.isLoading():
            tab.view.stop()
            return True
        return False

    # ---- fullscreen ------------------------------------------------------

    def on_fullscreen_request(self, request):
        try:
            on = bool(request.toggleOn())
            request.accept()
        except Exception:
            return
        self._set_fullscreen_chrome(on)

    def _set_fullscreen_chrome(self, on):
        """Take the window's own bars out of a page's fullscreen.

        A video that asks for fullscreen must fill the screen: the tool bar,
        the tab strip and the status line are exactly the bars a person sees at
        the top and bottom of the picture. Restoring puts back the tab strip
        and a find bar that was open, not a new one.
        """
        try:
            if on:
                self._chrome_before_page_fullscreen = (
                    self.toolbar.isVisible(),
                    self.tabs.tabBar().isVisible(),
                    self.find_bar.isVisible(),
                )
                self.toolbar.setVisible(False)
                self.tabs.tabBar().setVisible(False)
                self.statusBar().setVisible(False)
                self.find_bar.setVisible(False)
                self.showFullScreen()
            else:
                show_toolbar, show_tabs, find_open = \
                    self._chrome_before_page_fullscreen or (True, True, False)
                self.toolbar.setVisible(show_toolbar)
                self.tabs.tabBar().setVisible(show_tabs)
                self.statusBar().setVisible(True)
                self.find_bar.setVisible(find_open)
                self._chrome_before_page_fullscreen = None
                self.showNormal()
        except Exception:
            LOG.exception("could not toggle the fullscreen chrome")

    # ---- downloads -------------------------------------------------------

    def on_download_requested(self, item):
        suggested = (item.suggestedFileName() or "download").strip() or "download"
        folder = QStandardPaths.writableLocation(
            QStandardPaths.StandardLocation.DownloadLocation)
        if not folder:
            folder = os.path.expanduser("~")
        # A Guide-armed download (the download action, within 30 seconds)
        # saves to Downloads under its suggested or asked name instead of
        # the save dialog, which a spoken request cannot answer. A stale
        # arm is dropped, so a later manual download still asks.
        pending = getattr(self, "_guide_download", None)
        self._guide_download = None
        if pending and time.monotonic() - pending.get("at", 0) < 30:
            try:
                os.makedirs(folder, exist_ok=True)
                name = os.path.basename(
                    str(pending.get("filename") or suggested).replace("\\", "/")) or suggested
                stem, ext = os.path.splitext(name)
                candidate = name
                counter = 1
                while os.path.exists(os.path.join(folder, candidate)):
                    counter += 1
                    candidate = "%s (%d)%s" % (stem, counter, ext)
                item.setDownloadDirectory(folder)
                item.setDownloadFileName(candidate)
                item.receivedBytesChanged.connect(
                    lambda: self.on_download_progress(item))
                item.stateChanged.connect(
                    lambda state: self.on_download_state(item, state))
                item.accept()
                self._downloads.add(item)
                self._last_guide_download = {
                    "filename": candidate,
                    "path": os.path.join(folder, candidate),
                }
                self._set_status("Downloading %s\u2026" % candidate)
                self.progress_bar.setValue(0)
                self.progress_bar.setVisible(True)
                return
            except Exception:
                LOG.exception("guide download could not start; asking instead")
        path, _selected = QFileDialog.getSaveFileName(
            self, "Save download", os.path.join(folder, suggested))
        if not path:
            try:
                item.cancel()
            except Exception:
                pass
            return
        try:
            item.setDownloadDirectory(os.path.dirname(path) or folder)
            item.setDownloadFileName(os.path.basename(path))
            item.receivedBytesChanged.connect(
                lambda: self.on_download_progress(item))
            item.stateChanged.connect(
                lambda state: self.on_download_state(item, state))
            item.accept()
        except Exception as exc:
            self._set_status("Could not start the download: %s" % exc)
            return
        self._downloads.add(item)
        self._set_status("Downloading %s…" % os.path.basename(path))
        self.progress_bar.setValue(0)
        self.progress_bar.setVisible(True)

    def on_download_progress(self, item):
        try:
            total = item.totalBytes()
            if total > 0:
                self.progress_bar.setValue(
                    int(item.receivedBytes() * 100 / total))
                self.progress_bar.setVisible(True)
        except Exception:
            pass

    def on_download_state(self, item, state):
        try:
            if state == QWebEngineDownloadRequest.DownloadState.DownloadCompleted:
                name = item.downloadFileName() or "file"
                self._set_status("Downloaded %s" % name)
                self._downloads.discard(item)
            elif state in (
                    QWebEngineDownloadRequest.DownloadState.DownloadInterrupted,
                    QWebEngineDownloadRequest.DownloadState.DownloadCancelled):
                reason = item.interruptReasonString() or "the download failed"
                self._set_status("Download failed: %s" % reason)
                self._downloads.discard(item)
            if not self._downloads:
                self.progress_bar.setVisible(False)
        except Exception:
            pass

    # ---- external links / media -----------------------------------------

    def _launch_external(self, uri):
        scheme = urllib.parse.urlsplit(uri).scheme.lower()
        if scheme not in EXTERNAL_SCHEMES:
            self._set_status("Browse does not open this kind of link.")
            return
        try:
            if QDesktopServices.openUrl(QUrl(uri)):
                self._set_status("Opened in another app.")
                return
        except Exception:
            pass
        self._set_status("No app is registered for this link.")

    def set_page_media(self, tab, audio, video):
        self._media[id(tab)] = bool(audio) or bool(video)
        self._reconcile_media()

    def set_engine_audio(self, tab, on):
        self._engine_audio[id(tab)] = bool(on)
        self._reconcile_media()

    def _reconcile_media(self):
        if self._closing:
            return
        playing = any(self._media.values()) or any(self._engine_audio.values())
        try:
            if playing:
                self._inhibitor.inhibit("media playing")
            else:
                self._inhibitor.uninhibit()
        except Exception:
            pass

    def on_bridge_message(self, name, raw, tab):
        if name == "jawnos_adblock":
            self.on_adblock_message(raw, tab)
        elif name == "jawnos_measure":
            self.on_measure_message(raw, tab)
        elif name == "jawnos":
            self.on_media_message(raw, tab)
        elif name == "jawnos_browse":
            self.on_browse_message(raw)

    def on_media_message(self, raw, tab):
        try:
            payload = json.loads(raw)
        except (ValueError, TypeError):
            return
        if not isinstance(payload, dict) or payload.get("action") != "media_state":
            return
        if tab is not None:
            self.set_page_media(tab, payload.get("audio"), payload.get("video"))

    def on_browse_message(self, raw):
        """The page's ``JawnBrowse.open`` request becomes a tab in this window."""
        try:
            payload = json.loads(raw)
        except (ValueError, TypeError):
            return
        if not isinstance(payload, dict) or payload.get("action") != "browse":
            return
        uri = payload.get("url") or ""
        parsed = urllib.parse.urlsplit(str(uri))
        if parsed.scheme not in ("http", "https") or not parsed.netloc:
            return
        self.new_tab(uri=None, placeholder=False, switch=True)
        tab = self.current_tab()
        self._navigate(str(uri), tab)

    # ---- measure ---------------------------------------------------------

    def on_measure_message(self, raw, tab):
        if not raw:
            return
        # A message can only be a pick payload. Anything else is ignored; the
        # injected user script is the only thing that sends this handler a
        # message.
        if len(raw) > MAX_MEASURE_HTML * 3:
            return
        try:
            payload = json.loads(raw)
        except (ValueError, TypeError):
            return
        if not isinstance(payload, dict) or payload.get("action") != "pick":
            return
        if self.mode != "measure":
            return
        selector = payload.get("selector")
        document = payload.get("html")
        if not isinstance(selector, str) or not selector.strip():
            return
        if not isinstance(document, str) or not document:
            return
        index = payload.get("index")
        if not isinstance(index, int) or isinstance(index, bool) or index < 0:
            index = 0
        uri = payload.get("url") if isinstance(payload.get("url"), str) else ""
        title = payload.get("title") if isinstance(payload.get("title"), str) else ""
        document = document[:MAX_MEASURE_HTML]

        if not self.app:
            self._show_message(
                "Measuring needs an app",
                "This window was opened without an app name. Open the saved "
                "page from Internet and use its measure button.")
            return
        data = {
            "app": self.app,
            "uuid": self.uuid,
            "url": uri,
            "selector": selector,
            "index": index,
            "html": document,
            "title": title,
        }
        self._set_status("Measuring…")
        threading.Thread(target=self._measure_live, args=(data,),
                         name="browse-measure", daemon=True).start()

    def _arm_picker(self):
        tab = self.current_tab()
        if self.mode != "measure" or tab is None or tab.internal:
            return
        try:
            tab.page.runJavaScript(
                "window.__jawnosPicker && window.__jawnosPicker.arm(true);")
        except Exception:
            pass

    def _measure_live(self, data):
        answer = self.client.post_form("/manager/web/measure/live", data)
        self._relay.deliver.emit((self._after_measure_live, (data, answer)))

    def _after_measure_live(self, data, answer):
        if self._closing:
            return
        if not isinstance(answer, dict) or not answer.get("ok"):
            self._set_status("The manager did not measure this page.")
            self._show_message(
                "Could not measure",
                "The manager did not answer the live-page request. Check that "
                "it is running and that this app is signed in.")
            return
        candidates = answer.get("candidates")
        if not isinstance(candidates, list) or not candidates:
            self._set_status("")
            self._show_message(
                "Nothing to measure",
                "Nothing on this page read as a value. Try clicking the "
                "number itself.")
            return
        self._set_status("")
        self._show_candidates(data, answer, candidates)

    def _show_candidates(self, data, answer, candidates):
        dialog = QDialog(self)
        dialog.setWindowTitle("Choose what to measure")
        dialog.resize(680, 500)
        layout = QVBoxLayout(dialog)
        intro = QLabel(
            "Pick the shape that should be watched. Each one is tested "
            "against this page.")
        intro.setWordWrap(True)
        layout.addWidget(intro)

        scroll = QScrollArea()
        scroll.setWidgetResizable(True)
        inner = QWidget()
        inner_layout = QVBoxLayout(inner)
        group = QButtonGroup(dialog)
        choices = []
        first = None
        for candidate in candidates:
            if not isinstance(candidate, dict):
                continue
            spec = candidate.get("spec")
            if not isinstance(spec, dict):
                continue
            kind = str(candidate.get("kind") or "")
            value = str(candidate.get("value") or "")
            radio = QRadioButton("%s — %s" % (kind, value))
            spec_text = json.dumps(spec, sort_keys=True, ensure_ascii=False)
            radio.setToolTip(spec_text)
            inner_layout.addWidget(radio)
            spec_label = QLabel(spec_text)
            spec_label.setWordWrap(True)
            spec_label.setStyleSheet("color:#8e8e8e;")
            inner_layout.addWidget(spec_label)
            group.addButton(radio)
            choices.append((radio, spec))
            if first is None:
                first = radio
        if first is not None:
            first.setChecked(True)
        inner_layout.addStretch(1)
        scroll.setWidget(inner)
        layout.addWidget(scroll, 1)

        buttons = QDialogButtonBox(
            QDialogButtonBox.StandardButton.Save
            | QDialogButtonBox.StandardButton.Cancel)
        buttons.accepted.connect(dialog.accept)
        buttons.rejected.connect(dialog.reject)
        layout.addWidget(buttons)

        if not choices:
            dialog.deleteLater()
            self._show_message(
                "Nothing to measure",
                "Nothing on this page read as a value. Try clicking the "
                "number itself.")
            return
        accepted = dialog.exec() == QDialog.DialogCode.Accepted
        chosen = None
        if accepted:
            for radio, spec in choices:
                if radio.isChecked():
                    chosen = spec
                    break
        dialog.deleteLater()
        if chosen is None:
            self._set_status("")
            return
        # The launch contract carries no measure name (the live route accepts
        # one, but no caller supplies it), so this is the empty name the
        # confirmation form would have used. See the contract-gap note in the
        # module docstring.
        submit = {
            "app": self.app,
            "measure": str(answer.get("measure") or data.get("measure") or ""),
            "spec": json.dumps(chosen, ensure_ascii=False),
        }
        self._set_status("Saving the measure…")
        threading.Thread(target=self._measure_submit, args=(submit,),
                         name="browse-measure-save", daemon=True).start()

    def _measure_submit(self, submit):
        answer = self.client.post_form("/manager/web/measure/submit", submit)
        self._relay.deliver.emit((self._after_measure_submit, (answer,)))

    def _after_measure_submit(self, answer):
        if self._closing:
            return
        if isinstance(answer, dict):
            self._set_status("Measure saved.")
            self._show_message("Measure saved",
                               "The chosen shape is now stored for this app.")
        else:
            self._set_status("The measure was not saved.")
            self._show_message(
                "Not saved",
                "The manager did not answer the save request.")

    def _deliver(self, payload):
        callback, args = payload
        try:
            callback(*args)
        except Exception:
            LOG.exception("could not deliver a worker result")

    # ---- status / shutdown ----------------------------------------------

    def _set_status(self, text):
        try:
            self.status_label.setText(text or "")
        except Exception:
            pass

    def _show_message(self, title, body):
        if self._closing:
            return
        try:
            QMessageBox.information(self, title, body)
        except Exception:
            pass

    def _on_app_state(self, _state):
        self._sync_site()

    def focusInEvent(self, event):
        super().focusInEvent(event)
        self._sync_site()

    def focusOutEvent(self, event):
        super().focusOutEvent(event)
        self._sync_site()

    def _on_flush_timer(self):
        if self._closing:
            return
        threading.Thread(target=self.usage.flush, kwargs={"roll": True},
                         name="browse-flush", daemon=True).start()

    # ---- control socket --------------------------------------------------

    def start_control_server(self, listener=None, path=None):
        """Serve the local control socket; the GUI timer answers requests."""
        if self._closing or self._control_server is not None:
            return self._control_server
        path = path or control_socket_path()
        if listener is None:
            listener = control_listen(path, logger=LOG)
            if listener is None:
                return None
        self._control_server = BrowseControlServer.start_listener(
            listener, path, self._control_dispatch, logger=LOG)
        self._control_timer = QTimer(self)
        self._control_timer.setInterval(25)
        self._control_timer.timeout.connect(self._pump_control)
        self._control_timer.start()
        return self._control_server

    def _control_dispatch(self, request):
        """Runs on the control thread; the answer comes from the GUI thread."""
        if self._closing:
            return {"ok": False, "error": "the browser is closing"}
        box = {"event": threading.Event(), "value": None}
        self._control_queue.put((request, box))
        wait = CONTROL_HANDLER_WAIT
        if request.get("cmd") == "wait_for":
            try:
                wait = float(request.get("timeout") or 15) + 10.0
            except (TypeError, ValueError):
                pass
        if not box["event"].wait(wait):
            return {"ok": False, "error": "the browser did not answer"}
        return box["value"] or {"ok": False, "error": "the browser did not answer"}

    def _pump_control(self):
        if self._closing:
            return
        while True:
            try:
                request, box = self._control_queue.get_nowait()
            except queue.Empty:
                break
            answered = [False]

            def respond(result, _box=box, _answered=answered):
                if _answered[0]:
                    return
                _answered[0] = True
                _box["value"] = (result if isinstance(result, dict)
                                 else {"ok": False, "error": "no answer"})
                _box["event"].set()

            try:
                self._handle_control(request, respond)
            except Exception:
                LOG.exception("browse control command failed")
                respond({"ok": False, "error": "the browser could not run that"})

    def _raise_window(self):
        try:
            if self.isMinimized():
                self.showNormal()
            self.raise_()
            self.activateWindow()
        except Exception:
            pass

    def _control_open(self, uri, new_tab=True):
        """Open uri in this window: reuse a blank tab or add one."""
        tab = self.current_tab()
        if new_tab:
            reuse = False
            if tab is not None and getattr(tab, "internal", False):
                try:
                    current_url = tab.page.url().toString()
                except Exception:
                    current_url = ""
                reuse = current_url in ("", "about:blank")
            if not reuse:
                tab = self.new_tab(uri=None, placeholder=True, switch=True)
        elif tab is None:
            tab = self.new_tab(uri=None, placeholder=True, switch=True)
        if tab is None:
            return False
        if tab is not self.current_tab():
            try:
                self.tabs.setCurrentWidget(tab)
            except Exception:
                pass
        self._raise_window()
        return self._navigate(uri, tab)

    def _control_tabs_list(self):
        """The tab strip as {index, title, url, active} dicts, in order."""
        out = []
        try:
            count = self.tabs.count()
            current = self.tabs.currentIndex()
        except Exception:
            return out
        for i in range(count):
            widget = self.tabs.widget(i)
            url = ""
            try:
                url = widget.page.url().toString()
            except Exception:
                pass
            title = ""
            try:
                title = widget.current_title() or ""
            except Exception:
                pass
            if not title:
                try:
                    title = self.tabs.tabText(i) or ""
                except Exception:
                    pass
            out.append({"index": i,
                        "title": control_clean_text(title, 120),
                        "url": control_clean_text(url, 300),
                        "active": i == current})
        return out

    def _control_focused(self):
        try:
            return bool(self.isActiveWindow())
        except Exception:
            return False

    def _control_snapshot(self, respond, expect=None, meta=None):
        tab = self.current_tab()
        if tab is None:
            respond({"ok": False, "error": "there is no page open"})
            return
        try:
            uri = tab.page.url().toString()
        except Exception:
            uri = ""
        try:
            title = tab.page.title() or ""
        except Exception:
            title = ""
        try:
            loading = bool(tab.page.isLoading())
        except Exception:
            loading = False

        def got(raw):
            parsed = None
            if isinstance(raw, str):
                try:
                    parsed = json.loads(raw)
                except ValueError:
                    parsed = None
            elif isinstance(raw, dict):
                parsed = raw
            if not isinstance(parsed, dict):
                parsed = {}
            text = parsed.get("text")
            controls = snapshot_controls(parsed.get("controls"))
            self._last_controls = controls
            payload = snapshot_payload(uri, title, loading, text, controls=controls,
                                       media=parsed.get("media"),
                                       focused=getattr(self, "_control_focused", lambda: False)())
            payload["tabs"] = self._control_tabs_list()
            if isinstance(expect, dict) and expect:
                payload.update(control_expect_check(payload, expect))
            if isinstance(meta, dict):
                payload.update(meta)
            respond(payload)

        try:
            tab.page.runJavaScript(_SNAPSHOT_JS, got)
        except Exception:
            respond({"ok": False, "error": "the page could not be read"})

    def _control_settle(self, respond, expect=None, meta=None, start=None):
        """Give a possible navigation time to start and finish, then snapshot."""
        if self._closing:
            respond({"ok": False, "error": "the browser is closing"})
            return
        now = time.monotonic()
        first = start is None
        if first:
            start = now
        deadline = start + 4.5
        tab = self.current_tab()
        loading = False
        try:
            loading = bool(tab and tab.page.isLoading())
        except Exception:
            loading = False
        if (first or loading) and now < deadline:
            QTimer.singleShot(250 if first else 200,
                              lambda: self._control_settle(respond, expect, meta, start))
            return
        self._control_snapshot(respond, expect=expect, meta=meta)

    def _control_run_script(self, script, respond, expect=None, meta=None, missing_message=None):
        """Run one fixed action script and then return a fresh page snapshot."""
        tab = self.current_tab()
        if tab is None:
            respond({"ok": False, "error": "there is no page open"})
            return

        def after(result):
            if result is None or result == "missing":
                respond({"ok": False,
                         "error": missing_message or "That control is no longer on the page; read the page again."})
                return
            if result == "secret":
                respond({"ok": False,
                         "error": "I will not type into a password or file field."})
                return
            if result == "disabled":
                respond({"ok": False, "error": "That control is disabled."})
                return
            if result == "no_option":
                respond({"ok": False, "error": "That option is not in the list."})
                return
            if result == "not_select":
                respond({"ok": False, "error": "That control is not a list of options."})
                return
            text = str(result or "")
            if text != "ok":
                respond({"ok": False,
                         "error": "The page did not accept that action."})
                return
            self._control_settle(respond, expect=expect, meta=meta)

        try:
            tab.page.runJavaScript(script, after)
        except Exception:
            respond({"ok": False, "error": "The page could not run that action."})

    def _control_target(self, target, respond, want_field=False):
        self._last_controls = snapshot_controls(self._last_controls)
        key, error = resolve_control_target(self._last_controls, target)
        if error:
            respond({"ok": False, "error": error})
            return None
        control = next((c for c in self._last_controls if c.get("key") == key), None)
        if control is None:
            respond({"ok": False,
                     "error": "That control is no longer on the page; read the page again."})
            return None
        if want_field and not control.get("field"):
            respond({"ok": False, "error": "That control is not a text field."})
            return None
        if not want_field and control_is_destructive(control):
            label = control.get("label") or key
            respond({"ok": False,
                     "error": "That control looks destructive (\"" + label
                              + "\"); I will not press it without the person's confirmation."})
            return None
        return control

    def _control_click_point(self, tab, data):
        """Deliver a trusted mouse press/release at the control's centre."""
        if not isinstance(data, dict) or QMouseEvent is None or QPoint is None:
            return False
        try:
            px = float(data.get("x") or 0)
            py = float(data.get("y") or 0)
            vw = float(data.get("w") or 0)
            vh = float(data.get("h") or 0)
            proxy = tab.view.focusProxy() or tab.view
            if vw <= 0 or vh <= 0 or proxy is None:
                return False
            lx = max(1, min(proxy.width() - 1, int(px / vw * proxy.width())))
            ly = max(1, min(proxy.height() - 1, int(py / vh * proxy.height())))
            move = QMouseEvent(
                QEvent.Type.MouseMove, QPointF(lx, ly),
                proxy.mapToGlobal(QPoint(lx, ly)),
                Qt.MouseButton.NoButton, Qt.MouseButton.NoButton,
                Qt.KeyboardModifier.NoModifier)
            QApplication.sendEvent(proxy, move)
            for kind in (QEvent.Type.MouseButtonPress, QEvent.Type.MouseButtonRelease):
                ev = QMouseEvent(
                    kind, QPointF(lx, ly), proxy.mapToGlobal(QPoint(lx, ly)),
                    Qt.MouseButton.LeftButton, Qt.MouseButton.LeftButton,
                    Qt.KeyboardModifier.NoModifier)
                QApplication.sendEvent(proxy, ev)
            return True
        except Exception:
            return False

    def _control_click(self, target, respond, expect=None):
        control = self._control_target(target, respond)
        if control is None:
            return
        key = control["key"]
        tab = self.current_tab()
        if tab is None:
            respond({"ok": False, "error": "there is no page open"})
            return
        meta = {"action": "click", "target": key,
                "label": control.get("label") or ""}
        script = (
            "(function(){try{var el=(window.__jawnosFindKey?window.__jawnosFindKey('%s'):document.querySelector('[data-jawnos-key=\"%s\"]'));"
            "if(!el)return 'missing';if(el.ownerDocument&&el.ownerDocument!==document)return 'frame';if(el.disabled)return 'disabled';"
            "var r=el.getBoundingClientRect();"
            "if(r.width<=0||r.height<=0){try{el.scrollIntoView({block:'center',inline:'center'});}"
            "catch(e){}r=el.getBoundingClientRect();}"
            "if(r.width<=0||r.height<=0)return 'invisible';"
            "return JSON.stringify({ok:1,x:r.left+r.width/2,y:r.top+r.height/2,"
            "w:window.innerWidth,h:window.innerHeight});}"
            "catch(e){return 'error:'+String(e);}})()" % (key, key)
        )

        def fallback_after(result):
            if result != "ok":
                respond({"ok": False, "error": "The page did not accept that action."})
                return
            self._control_settle(respond, expect=expect, meta=meta)

        fallback = (
            "(function(){try{var el=(window.__jawnosFindKey?window.__jawnosFindKey('%s'):document.querySelector('[data-jawnos-key=\"%s\"]'));"
            "if(!el)return 'missing';el.click();return 'ok';}"
            "catch(e){return 'error';}})()" % (key, key)
        )

        def after(result):
            if result is None or result == "missing":
                respond({"ok": False,
                         "error": "That control is no longer on the page; read the page again."})
                return
            if result == "disabled":
                respond({"ok": False, "error": "That control is disabled."})
                return
            if result == "invisible":
                respond({"ok": False, "error": "That control is not visible on the page."})
                return
            if result == "frame":
                # Frame-relative coordinates would click the wrong place in
                # the top page; the element's own click() is the honest path.
                try:
                    tab.page.runJavaScript(fallback, fallback_after)
                except Exception:
                    respond({"ok": False, "error": "The page could not run that action."})
                return
            text = str(result or "")
            if text.startswith("error"):
                respond({"ok": False, "error": "The page did not accept that action."})
                return
            try:
                data = json.loads(text)
            except (ValueError, TypeError):
                data = None
            if self._control_click_point(tab, data):
                self._control_settle(respond, expect=expect, meta=meta)
                return
            try:
                tab.page.runJavaScript(fallback, fallback_after)
            except Exception:
                respond({"ok": False, "error": "The page could not run that action."})

        try:
            tab.page.runJavaScript(script, after)
        except Exception:
            respond({"ok": False, "error": "The page could not run that action."})

    def _control_fill(self, target, text, append, respond, expect=None):
        control = self._control_target(target, respond, want_field=True)
        if control is None:
            return
        key = control["key"]
        text = text if isinstance(text, str) else ""
        script = (
            "(function(){try{var el=(window.__jawnosFindKey?window.__jawnosFindKey('%s'):document.querySelector('[data-jawnos-key=\"%s\"]'));"
            "if(!el)return 'missing';var tag=(el.tagName||'').toLowerCase();"
            "if(tag==='input'&&(String(el.type||'').toLowerCase()==='password'||"
            "String(el.type||'').toLowerCase()==='file'))return 'secret';"
            "if(el.disabled||el.readOnly)return 'disabled';"
            "var want=%s;var append=%s;"
            "if(tag==='select'){var found=null;for(var i=0;i<el.options.length;i++){"
            "var o=el.options[i];if(o.value===want||String(o.textContent||'').trim()===want){found=o;break;}}"
            "if(!found)return 'no_option';found.selected=true;el.value=found.value;}"
            "else{var vw=(el.ownerDocument&&el.ownerDocument.defaultView)||window;"
            "var proto=tag==='textarea'?vw.HTMLTextAreaElement.prototype:vw.HTMLInputElement.prototype;"
            "var desc=Object.getOwnPropertyDescriptor(proto,'value');"
            "var value=append?String(el.value||'')+want:want;"
            "if(desc&&desc.set){desc.set.call(el,value);}else{el.value=value;}}"
            "if(el.focus){try{el.focus();}catch(e){}}"
            "var vw2=(el.ownerDocument&&el.ownerDocument.defaultView)||window;"
            "el.dispatchEvent(new vw2.Event('input',{bubbles:true}));"
            "el.dispatchEvent(new vw2.Event('change',{bubbles:true}));return 'ok';}"
            "catch(e){return 'error:'+String(e);}})()"
        ) % (key, key, json.dumps(text), "true" if append else "false")
        self._control_run_script(
            script, respond, expect=expect,
            meta={"action": "type" if append else "fill", "target": key,
                  "label": control.get("label") or ""})

    def _control_select(self, target, text, respond, expect=None):
        control = self._control_target(target, respond, want_field=True)
        if control is None:
            return
        if (control.get("role") or "") != "select":
            respond({"ok": False, "error": "That control is not a list of options."})
            return
        key = control["key"]
        script = (
            "(function(){try{var el=(window.__jawnosFindKey?window.__jawnosFindKey('%s'):document.querySelector('[data-jawnos-key=\"%s\"]'));"
            "if(!el)return 'missing';if((el.tagName||'').toLowerCase()!=='select')return 'not_select';"
            "if(el.disabled)return 'disabled';var want=String(%s).trim();"
            "var found=null;for(var i=0;i<el.options.length;i++){var o=el.options[i];"
            "if(String(o.value)===want||String(o.textContent||'').trim()===want){found=o;break;}}"
            "if(!found){for(var j=0;j<el.options.length;j++){var p=el.options[j];"
            "if(String(p.value).toLowerCase()===want.toLowerCase()||"
            "String(p.textContent||'').trim().toLowerCase()===want.toLowerCase()){found=p;break;}}}"
            "if(!found)return 'no_option';found.selected=true;el.value=found.value;"
            "var vw=(el.ownerDocument&&el.ownerDocument.defaultView)||window;"
            "el.dispatchEvent(new vw.Event('input',{bubbles:true}));"
            "el.dispatchEvent(new vw.Event('change',{bubbles:true}));return 'ok';}"
            "catch(e){return 'error:'+String(e);}})()"
        ) % (key, key, json.dumps(text))
        self._control_run_script(
            script, respond, expect=expect,
            meta={"action": "select", "target": key,
                  "label": control.get("label") or ""})

    def _control_hover(self, target, respond, expect=None):
        control = self._control_target(target, respond)
        if control is None:
            return
        key = control["key"]
        script = (
            "(function(){try{var el=(window.__jawnosFindKey?window.__jawnosFindKey('%s'):document.querySelector('[data-jawnos-key=\"%s\"]'));"
            "if(!el)return 'missing';var r=el.getBoundingClientRect();"
            "var opts={bubbles:true,cancelable:true,view:window,"
            "clientX:r.left+r.width/2,clientY:r.top+r.height/2};"
            "['pointerover','mouseover','mouseenter','mousemove'].forEach(function(t){"
            "try{el.dispatchEvent(new MouseEvent(t,opts));}catch(e){}});"
            "return JSON.stringify({ok:1,x:r.left+r.width/2,y:r.top+r.height/2,"
            "w:window.innerWidth,h:window.innerHeight});}"
            "catch(e){return 'error:'+String(e);}})()" % (key, key)
        )
        tab = self.current_tab()
        if tab is None:
            respond({"ok": False, "error": "there is no page open"})
            return

        def after(result):
            if result is None or result == "missing":
                respond({"ok": False,
                         "error": "That control is no longer on the page; read the page again."})
                return
            text = str(result or "")
            if text.startswith("error"):
                respond({"ok": False, "error": "The page did not accept that action."})
                return
            try:
                data = json.loads(text)
            except (ValueError, TypeError):
                data = None
            if isinstance(data, dict) and QMouseEvent is not None and QPoint is not None:
                try:
                    px = float(data.get("x") or 0)
                    py = float(data.get("y") or 0)
                    vw = float(data.get("w") or 0)
                    vh = float(data.get("h") or 0)
                    proxy = tab.view.focusProxy() or tab.view
                    if vw > 0 and vh > 0 and proxy is not None:
                        lx = max(1, min(proxy.width() - 1, int(px / vw * proxy.width())))
                        ly = max(1, min(proxy.height() - 1, int(py / vh * proxy.height())))
                        ev = QMouseEvent(
                            QEvent.Type.MouseMove, QPointF(lx, ly),
                            proxy.mapToGlobal(QPoint(lx, ly)),
                            Qt.MouseButton.NoButton, Qt.MouseButton.NoButton,
                            Qt.KeyboardModifier.NoModifier)
                        QApplication.sendEvent(proxy, ev)
                except Exception:
                    pass
            self._control_settle(
                respond, expect=expect,
                meta={"action": "hover", "target": key,
                      "label": control.get("label") or ""})

        try:
            tab.page.runJavaScript(script, after)
        except Exception:
            respond({"ok": False, "error": "The page could not run that action."})

    def _control_key(self, key, mods, respond, expect=None):
        tab = self.current_tab()
        if tab is None:
            respond({"ok": False, "error": "there is no page open"})
            return
        if QKeyEvent is None:
            respond({"ok": False, "error": "The page cannot take a key on this build."})
            return
        spec = {
            "enter": ("Key_Return", "\r"),
            "escape": ("Key_Escape", ""),
            "tab": ("Key_Tab", ""),
            "space": ("Key_Space", " "),
            "up": ("Key_Up", ""),
            "down": ("Key_Down", ""),
            "left": ("Key_Left", ""),
            "right": ("Key_Right", ""),
            "home": ("Key_Home", ""),
            "end": ("Key_End", ""),
            "pageup": ("Key_PageUp", ""),
            "pagedown": ("Key_PageDown", ""),
        }.get(key)
        if spec is None:
            respond({"ok": False, "error": "I do not know that key."})
            return
        qkey = getattr(Qt.Key, spec[0], None)
        if qkey is None:
            respond({"ok": False, "error": "That key is not available on this build."})
            return
        modifiers = Qt.KeyboardModifier.NoModifier
        if "shift" in (mods or []):
            modifiers = Qt.KeyboardModifier.ShiftModifier
        try:
            target = tab.view.focusProxy() or tab.view
            for kind in (QEvent.Type.KeyPress, QEvent.Type.KeyRelease):
                event = QKeyEvent(kind, qkey, modifiers, spec[1])
                QApplication.sendEvent(target, event)
        except Exception:
            respond({"ok": False, "error": "The page did not accept that key."})
            return
        self._control_settle(
            respond, expect=expect,
            meta={"action": "key", "key": key, "mods": list(mods or [])})

    def _control_scroll(self, direction, amount, respond, expect=None):
        delta = (1 if direction == "down" else -1) * int(amount) * 400
        script = (
            "(function(){try{window.scrollBy(0,%d);return 'ok';}"
            "catch(e){return 'error:'+String(e);}})()" % delta
        )
        self._control_run_script(
            script, respond, expect=expect,
            meta={"action": "scroll", "direction": direction, "amount": amount})

    def _control_history(self, which, respond, expect=None):
        tab = self.current_tab()
        if tab is None:
            respond({"ok": False, "error": "there is no page open"})
            return
        history = tab.page.history()
        if which == "back":
            if not history.canGoBack():
                respond({"ok": False, "error": "There is no page back."})
                return
            history.back()
        elif which == "forward":
            if not history.canGoForward():
                respond({"ok": False, "error": "There is no page forward."})
                return
            history.forward()
        else:
            tab.view.reload()
        self._control_settle(respond, expect=expect, meta={"action": which})

    def _control_navigate(self, uri, new_tab, respond, expect=None, action="open"):
        ok = self._control_open(uri, new_tab)
        if not ok:
            message = ""
            try:
                message = self.status_label.text()
            except Exception:
                pass
            respond({"ok": False,
                     "error": message or "the page could not be opened"})
            return
        self._control_settle(respond, expect=expect,
                             meta={"action": action, "url": uri})

    def _control_search(self, query, respond, expect=None):
        query = " ".join(str(query or "").split())
        if not query:
            respond({"ok": False, "error": "What should I search for?"})
            return
        uri = SEARCH_PREFIX + urllib.parse.quote_plus(query)
        self._control_navigate(uri, True, respond, expect=expect, action="search")

    def _control_switch_tab(self, target, respond, expect=None):
        index, error = resolve_tab_target(self._control_tabs_list(), target)
        if error:
            respond({"ok": False, "error": error})
            return
        try:
            self.tabs.setCurrentIndex(index)
        except Exception:
            respond({"ok": False, "error": "That tab could not be shown."})
            return
        self._raise_window()
        self._control_settle(respond, expect=expect,
                             meta={"action": "switch_tab", "tab_index": index,
                                   "tabs": self._control_tabs_list()})

    def _control_new_tab(self, url, respond, expect=None):
        if url:
            if not self._control_open(url, True):
                message = ""
                try:
                    message = self.status_label.text()
                except Exception:
                    pass
                respond({"ok": False, "error": message or "the page could not be opened"})
                return
            self._control_settle(respond, expect=expect,
                                 meta={"action": "new_tab", "url": url,
                                       "tabs": self._control_tabs_list()})
            return
        tab = self.new_tab(uri=None, placeholder=True, switch=True)
        if tab is None:
            respond({"ok": False, "error": "A new tab could not be opened."})
            return
        self._raise_window()
        self._control_settle(respond, expect=expect,
                             meta={"action": "new_tab", "tabs": self._control_tabs_list()})

    def _control_close_tab(self, target, respond, expect=None):
        tabs = self._control_tabs_list()
        if len(tabs) <= 1:
            respond({"ok": False,
                     "error": "That is the only tab; close the browser window to close it."})
            return
        if target is None:
            try:
                index = self.tabs.currentIndex()
            except Exception:
                index = 0
        else:
            index, error = resolve_tab_target(tabs, target)
            if error:
                respond({"ok": False, "error": error})
                return
        tab = self.tabs.widget(index)
        if not isinstance(tab, BrowserTab):
            respond({"ok": False, "error": "That tab could not be closed."})
            return
        self.close_tab(tab)
        self._control_settle(respond, expect=expect,
                             meta={"action": "close_tab", "tab_index": index,
                                   "tabs": self._control_tabs_list()})

    def _control_wait_for(self, want, timeout, respond, expect=None):
        """Poll snapshots until every condition holds or the timeout passes."""
        start = time.monotonic()
        deadline = start + float(timeout)

        def check():
            if self._closing:
                respond({"ok": False, "error": "the browser is closing"})
                return

            def got(payload):
                if not isinstance(payload, dict) or not payload.get("ok"):
                    respond(payload if isinstance(payload, dict)
                            else {"ok": False, "error": "the page could not be read"})
                    return
                found = wait_want_match(payload, want)
                now = time.monotonic()
                if found or now >= deadline:
                    payload["action"] = "wait_for"
                    payload["found"] = 1 if found else 0
                    payload["waited_ms"] = int((now - start) * 1000)
                    payload["want"] = want
                    respond(payload)
                    return
                QTimer.singleShot(300, check)

            self._control_snapshot(got, expect=expect)

        check()

    def _control_find(self, query, nxt, respond, expect=None):
        tab = self.current_tab()
        if tab is None:
            respond({"ok": False, "error": "there is no page open"})
            return
        script = (
            "(function(){try{var hay=String(document.body?document.body.innerText:'').toLowerCase();"
            "var needle=%s;if(!needle)return '0';var n=0;var i=0;"
            "while((i=hay.indexOf(needle,i))>=0&&n<1000){n++;i+=needle.length;}"
            "return String(n);}catch(e){return '0';}})()" % json.dumps(query.lower())
        )

        def after_count(result):
            try:
                matches = int(str(result))
            except (TypeError, ValueError):
                matches = 0
            self._find(query)
            self._control_settle(respond, expect=expect,
                                 meta={"action": "find", "query": query,
                                       "matches": matches, "next": bool(nxt)})

        try:
            tab.page.runJavaScript(script, after_count)
        except Exception:
            after_count("0")

    def _control_media(self, action, respond, expect=None, position=None, percent=None):
        snippets = {
            "play": "if(el.paused){var p=el.play();if(p&&p.catch)p.catch(function(){});}",
            "pause": "if(!el.paused)el.pause();",
            "toggle": "if(el.paused){var p=el.play();if(p&&p.catch)p.catch(function(){});}else el.pause();",
            "mute": "el.muted=true;",
            "unmute": "el.muted=false;",
            "fullscreen": "var t=el.requestFullscreen?el:document.documentElement;if(t&&t.requestFullscreen)t.requestFullscreen();",
        }
        meta = {"action": "media", "media_action": action}
        if action == "seek":
            if percent is not None:
                snippet = ("if(isFinite(el.duration)&&el.duration>0)"
                           "el.currentTime=el.duration*(%s/100);" % json.dumps(float(percent)))
                meta["percent"] = percent
            else:
                snippet = "el.currentTime=%s;" % json.dumps(float(position or 0))
                meta["position"] = position
            script = (
                "(function(){try{var el=document.querySelector('video')||document.querySelector('audio');"
                "if(!el)return 'missing';%sreturn 'ok';}"
                "catch(e){return 'error:'+String(e);}})()" % snippet
            )
            self._control_run_script(script, respond, expect=expect, meta=meta,
                                     missing_message="There is no audio or video on this page.")
            return
        if action == "exit_fullscreen":
            script = ("(function(){try{if(document.fullscreenElement)document.exitFullscreen();"
                      "return 'ok';}catch(e){return 'error:'+String(e);}})()")
            self._control_run_script(script, respond, expect=expect, meta=meta,
                                     missing_message="There is no fullscreen media to leave.")
            return
        snippet = snippets.get(action, "")
        script = (
            "(function(){try{var el=document.querySelector('video')||document.querySelector('audio');"
            "if(!el)return 'missing';%sreturn 'ok';}"
            "catch(e){return 'error:'+String(e);}})()" % snippet
        )
        self._control_run_script(script, respond, expect=expect, meta=meta,
                                 missing_message="There is no audio or video on this page.")

    def _arm_guide_download(self, filename):
        self._guide_download = {"filename": filename or "", "at": time.monotonic()}
        self._last_guide_download = None

    def _control_download(self, url, filename, target, respond, expect=None):
        """Start a download without the save dialog: by address, or by
        clicking the control that downloads. The dialog handler honours
        the arm only within 30 seconds (see on_download_requested)."""
        if target is not None:
            control = self._control_target(target, respond)
            if control is None:
                return
            self._arm_guide_download(filename)

            def wrapped(result):
                if isinstance(result, dict) and result.get("ok"):
                    result["action"] = "download"
                    result["download"] = (
                        getattr(self, "_last_guide_download", None)
                        or {"filename": filename or control.get("label") or ""})
                respond(result)

            self._control_click(target, wrapped, expect=expect)
            return
        tab = self.current_tab()
        if tab is None:
            respond({"ok": False, "error": "there is no page open"})
            return
        page = tab.page
        if not hasattr(page, "download"):
            respond({"ok": False,
                     "error": "This browser build cannot download by address; ask me to click the download link instead."})
            return
        self._arm_guide_download(filename)
        try:
            if filename:
                try:
                    page.download(QUrl(url), filename)
                except TypeError:
                    page.download(QUrl(url))
            else:
                page.download(QUrl(url))
        except Exception:
            self._guide_download = None
            respond({"ok": False, "error": "That download could not be started."})
            return
        self._control_settle(respond, expect=expect,
                             meta={"action": "download", "url": url,
                                   "download": getattr(self, "_last_guide_download", None)
                                   or {"filename": filename or ""}})

    def _handle_control(self, request, respond):
        cmd = request.get("cmd")
        expect = request.get("expect")
        if cmd == "ping":
            respond({"ok": True, "app": "jawnos-browse", "pid": os.getpid(),
                     "mode": self.mode})
        elif cmd == "focus":
            self._raise_window()
            respond({"ok": True})
        elif cmd == "open":
            self._control_navigate(request.get("url") or "",
                                   request.get("new_tab", True), respond,
                                   expect=expect, action="open")
        elif cmd == "search":
            self._control_search(request.get("query") or "", respond, expect=expect)
        elif cmd == "read":
            self._control_snapshot(respond, expect=expect)
        elif cmd == "click":
            self._control_click(request.get("target") or "", respond, expect=expect)
        elif cmd in ("fill", "type"):
            self._control_fill(request.get("target") or "", request.get("text") or "",
                               cmd == "type", respond, expect=expect)
        elif cmd == "hover":
            self._control_hover(request.get("target") or "", respond, expect=expect)
        elif cmd == "select":
            self._control_select(request.get("target") or "",
                                 request.get("text") or "", respond, expect=expect)
        elif cmd == "key":
            self._control_key(request.get("key") or "",
                              request.get("mods") or [], respond, expect=expect)
        elif cmd == "scroll":
            self._control_scroll(request.get("direction") or "down",
                                 request.get("amount") or 3, respond, expect=expect)
        elif cmd in ("back", "forward", "reload"):
            self._control_history(cmd, respond, expect=expect)
        elif cmd == "tabs":
            self._control_snapshot(respond, expect=expect,
                                   meta={"action": "tabs", "tabs": self._control_tabs_list()})
        elif cmd == "switch_tab":
            self._control_switch_tab(request.get("target"), respond, expect=expect)
        elif cmd == "new_tab":
            self._control_new_tab(request.get("url") or "", respond, expect=expect)
        elif cmd == "close_tab":
            self._control_close_tab(request.get("target"), respond, expect=expect)
        elif cmd == "wait_for":
            self._control_wait_for(request.get("want") or {},
                                   request.get("timeout") or 15, respond, expect=expect)
        elif cmd == "find":
            self._control_find(request.get("query") or "",
                               bool(request.get("next")), respond, expect=expect)
        elif cmd == "media":
            self._control_media(request.get("action") or "", respond, expect=expect,
                                position=request.get("position"),
                                percent=request.get("percent"))
        elif cmd == "download":
            self._control_download(request.get("url") or "",
                                   request.get("filename") or "",
                                   request.get("target"), respond, expect=expect)
        else:
            respond({"ok": False, "error": "unknown command"})

    def shutdown(self):
        if self._closing:
            return
        self._closing = True
        try:
            self._flush_timer.stop()
        except Exception:
            pass
        try:
            if self._control_timer is not None:
                self._control_timer.stop()
        except Exception:
            pass
        try:
            if self._control_server is not None:
                self._control_server.stop()
                self._control_server = None
        except Exception:
            LOG.exception("could not stop the browse control socket")
        try:
            while True:
                _request, box = self._control_queue.get_nowait()
                box["value"] = {"ok": False, "error": "the browser is closing"}
                box["event"].set()
        except queue.Empty:
            pass
        try:
            self._inhibitor.uninhibit()
        except Exception:
            pass
        try:
            self.usage.shutdown()
        except Exception:
            LOG.exception("could not flush site time")

    def closeEvent(self, event):
        self.shutdown()
        self._close_pages()
        super().closeEvent(event)

    def _close_pages(self):
        """Drop the pages before the profile goes, so Qt tears down cleanly."""
        try:
            if self.tabs is None:
                return
            while self.tabs.count():
                tab = self.tabs.widget(0)
                self.tabs.removeTab(0)
                if isinstance(tab, BrowserTab):
                    try:
                        tab.view.stop()
                    except Exception:
                        pass
                    try:
                        tab.page.deleteLater()
                    except Exception:
                        pass
                    tab.deleteLater()
        except Exception:
            pass


# --------------------------------------------------------------------------
# Entry point
# --------------------------------------------------------------------------

def _parser():
    parser = argparse.ArgumentParser(
        prog="jawnos-browse",
        description="JawnOS Browse -- the native Qt WebEngine browser window.",
        epilog="The window posts site-time spans and live page measures through "
               "the desktop app's stored manager ticket.",
    )
    parser.add_argument("--manager", default="",
                        help="the manager URL that launched this window")
    parser.add_argument("--url", default="", help="address to open")
    parser.add_argument("--mode", choices=("browse", "measure"),
                        default="browse", help="arm the element picker in measure mode")
    parser.add_argument("--app", default="", help="app to store a measure for")
    parser.add_argument("--uuid", default="", help="saved-page uuid to measure")
    parser.add_argument("--token", default="",
                        help="unused; accepted for the launcher contract")
    parser.add_argument("--check", "--dry-run", dest="check", action="store_true",
                        help="construct the window and exit without loading a page")
    return parser


def main(argv=None):
    args = _parser().parse_args(argv)
    # Another Browse window already owns the profile: hand it the address (or
    # just raise it) and leave before this process starts Qt.
    if not args.check:
        forwarded = forward_to_running(args)
        if isinstance(forwarded, dict):
            if not forwarded.get("ok"):
                sys.stderr.write(
                    "jawnos-browse: %s\n"
                    % (forwarded.get("error") or "the running window could not open that"))
                return 1
            return 0
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    if not _QT_OK:
        sys.stderr.write(
            "jawnos-browse: PySide6 with Qt WebEngine is required (%s)\n"
            % _QT_ERROR)
        return 2
    # Before QApplication: Qt WebEngine reads the VA-API driver and the
    # Chromium flags when it initialises.
    gpu.prepare_env()
    prepare_wayland_env()
    # Qt's AT-SPI bridge is normally dormant until a screen reader asks for
    # it. The GTK desktop companion reads AT-SPI controls to keep off browser
    # chrome (the back button, tabs and their close buttons), so make this
    # house application expose its controls.
    if sys.platform.startswith("linux"):
        os.environ.setdefault("QT_LINUX_ACCESSIBILITY_ALWAYS_ON", "1")
    # Record the tree before any page exists, so a certificate error can
    # consult this install's anchors.
    try:
        trust.set_tree(core.load_settings().get("jawn_dir"))
    except Exception:
        trust.set_tree(None)

    app = QApplication([sys.argv[0]])
    app.setApplicationName("JawnOS Browse")
    app.setApplicationDisplayName("JawnOS Browse")
    app.setOrganizationName("JawnOS")
    try:
        app.setDesktopFileName("jawnos-browse")
    except Exception:
        pass

    # Bind the local control socket before the window exists (the listening
    # socket is the single-instance mutex). A loser of the bind race forwards
    # to the winner. Measure mode and --check keep their own window.
    listener = None
    control_path = ""
    if not args.check and args.mode != "measure":
        control_path = control_socket_path()
        listener = control_listen(control_path, logger=LOG)
        if listener is None:
            forwarded = forward_to_running(args)
            if isinstance(forwarded, dict):
                if not forwarded.get("ok"):
                    sys.stderr.write(
                        "jawnos-browse: %s\n"
                        % (forwarded.get("error")
                           or "the running window could not open that"))
                    return 1
                return 0

    try:
        window = BrowserWindow(args, check=args.check)
    except Exception:
        if listener is not None:
            try:
                listener.close()
            except OSError:
                pass
            try:
                os.unlink(control_path)
            except OSError:
                pass
        raise
    if args.check:
        window.close()
        _flush_deferred_deletes()
        print("jawnos-browse: window constructed")
        return 0
    if listener is not None:
        window.start_control_server(listener=listener, path=control_path)
    window.show()
    QTimer.singleShot(0, window._sync_site)
    code = app.exec()
    # The profile lives as long as the application; every page has to be gone
    # before it is released. closeEvent queued the deletions, so run them now,
    # while the profile is still held, rather than let the application's own
    # teardown delete the profile under a live page.
    window.shutdown()
    window._close_pages()
    _flush_deferred_deletes()
    return code


def _flush_deferred_deletes():
    """Run deleteLater() events now, so pages are gone before the profile."""
    try:
        QApplication.sendPostedEvents(None, QEvent.Type.DeferredDelete)
    except Exception:
        pass


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
