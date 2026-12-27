"""The toolkit-neutral half of the page <-> app bridge.

The embedded Manager page talks to the desktop app through
``window.webkit.messageHandlers.jawnos`` (app key, peer windows, media state)
and ``...jawnos_browse`` (the native Browse window). WebKitGTK registers those
handlers itself; the Qt WebEngine shell installs a shim that forwards the same
messages over QWebChannel. Both shells need the same app key, the same Browse
launcher and the same injected page scripts, so they live here instead of in
either shell module.
"""

import base64
import html as htmlmod
import json
import math
import os
import shutil
import sys
from urllib.parse import urlparse

from . import DESKTOP_DIR, core

IS_WINDOWS = os.name == "nt"

# At document start the page can see that it is running inside the desktop app.
# universal.js keys its app login off this, the same way the phone keys off the
# Android bridge.
DESKTOP_MARKER_JS = "window.JawnDesktop = window.JawnDesktop || {};"

# The desktop shell draws the camera gaze ring in a native click-through overlay
# above every window. The page checks this marker before posting gaze_overlay
# messages, so a plain browser or an older shell keeps drawing the DOM ring.
GAZE_OVERLAY_JS = ("window.JawnDesktop = window.JawnDesktop || {}; "
                   "window.JawnDesktop.gazeOverlay = true;")

# On the JawnOS compositor the compositor paints the wallpaper behind the page.
# When this marker is present the page leaves its full-screen #background canvas
# empty (and makes its document background transparent) so the compositor's
# background layer shows through; the wallpaper tone/ink helpers still run.
HOST_BACKDROP_JS = """
(function () {
    window.JawnDesktop = window.JawnDesktop || {};
    window.JawnDesktop.hostBackdrop = true;
    window.JawnDesktop.hostWindows = true;
    function mark() {
        try {
            if (document.documentElement && document.documentElement.classList) {
                document.documentElement.classList.add('host_backdrop');
            }
            if (document.body && document.body.classList) {
                document.body.classList.add('host_backdrop');
            }
        } catch (e) {}
    }
    mark();
    try {
        if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', mark);
        }
    } catch (e) {}
})();
"""

# The Internet app's Browse tab calls JawnBrowse.open(url, mode, app, uuid).
# This shim is the desktop half of that contract: a real browser window is a
# sibling process, so the manager page can only ask this app to start it. The
# handler is separate from the `jawnos` channel, which is the app-key/window
# bridge the manager already uses.
BROWSE_BRIDGE_JS = """
(function () {
    if (window.JawnBrowse) { return; }
    window.JawnBrowse = {
        open: function (url, mode, app, uuid) {
            try {
                window.webkit.messageHandlers.jawnos_browse.postMessage(JSON.stringify({
                    action: 'browse',
                    url: String(url || ''),
                    mode: mode === 'measure' ? 'measure' : 'browse',
                    app: String(app || ''),
                    uuid: String(uuid || '')
                }));
            } catch (e) {}
        }
    };
})();
"""

# Report whether the page is playing audio or video. WebKit's
# is-playing-audio only covers sound, so a muted video (or one with a silent
# track) left the desktop's own power manager to blank the display while it
# played. The page posts this to the same `jawnos` handler the key bridge uses;
# the shell reconciles it with the engine's own audio flag.
MEDIA_MONITOR_JS = """
(function () {
    var last = '';
    function mediaState() {
        var audio = false, video = false;
        var els = document.querySelectorAll('audio,video');
        for (var i = 0; i < els.length; i++) {
            var el = els[i];
            if (el.paused || el.ended) { continue; }
            if (el.tagName.toLowerCase() === 'video') { video = true; }
            else { audio = true; }
        }
        return { audio: audio, video: video };
    }
    function report() {
        var s = mediaState();
        var key = (s.audio ? 'a' : '') + (s.video ? 'v' : '');
        if (key === last) { return; }
        last = key;
        try {
            window.webkit.messageHandlers.jawnos.postMessage(JSON.stringify({
                action: 'media_state', audio: s.audio, video: s.video
            }));
        } catch (e) {}
    }
    setInterval(report, 2000);
    ['play', 'playing', 'pause', 'ended', 'emptied'].forEach(function (ev) {
        document.addEventListener(ev, report, true);
    });
    window.addEventListener('load', report);
    report();
})();
"""


# ---- native video hosting ---------------------------------------------------
# The desktop shell is itself a QWebEngineView. A page can ask it to place a
# second, native QWebEngineView over a rectangle -- the Music video, drawn by a
# view of its own instead of the in-page <video>. Chromium's decode and
# compositor are process-wide, so a second view does not by itself make decoding
# cheaper; it is a seam for a path the page cannot reach (a dedicated renderer,
# or a hardware-overlay surface). The marker below is the feature detection the
# web app needs: it names the host and says whether this build can embed.
#
# Only the shell injects it, and only into a page the shell hosts (the Manager).
# Browse has its own page scripts and a plain browser injects nothing, so both
# keep their <video> and the absent marker is the fallback signal. The shape is
# documented in docs/video-engine-embed.md.

VIDEO_HOST_KIND = "qwebengine"
VIDEO_HOST_API = 1


def video_host_flags(hostable, embed_supported=False, *, native=False,
                     captions=False, kind=VIDEO_HOST_KIND):
    """The capability record advertised by the shell, or None.

    ``hostable`` is False for any page not hosted by the desktop shell (a plain
    browser, or Browse), which is what keeps the marker absent there.
    ``embed_supported`` is the shell's own capability: this build can place a
    native child QWebEngineView over the page. The marker is still exposed when
    it is false, so the web app can tell "inside our shell, but no embed" from
    "not our shell at all". ``kind`` names the hosting engine (``jawn-web`` for
    the standalone Wayland shell), and ``native``/``captions`` advertise the
    native video picture host (windowed/theatre) and an over-picture caption
    line.
    """
    if not hostable:
        return None
    flags = {
        "kind": kind,
        "api": VIDEO_HOST_API,
        "canEmbed": bool(embed_supported),
        "embedded": False,
    }
    if native:
        flags["native"] = True
        flags["captions"] = bool(captions)
    return flags


def video_host_js(hostable, embed_supported=False, *, native=False,
                  captions=False, kind=VIDEO_HOST_KIND):
    """The page script that advertises native video hosting, or ''.

    Two globals, both absent on an external page:

        window.jawnosVideoHost       == "qwebengine"
        window.JawnDesktop.videoHost == {kind, api, canEmbed, embedded}

    A page feature-detects with

        var host = window.JawnDesktop && window.JawnDesktop.videoHost;
        if (host && host.canEmbed) { ... } else { /* keep <video> */ }

    ``embedded`` flips to true only once a child view is actually on screen;
    ``canEmbed`` is the build capability. The script is idempotent and runs at
    document creation, after the desktop marker, so JawnDesktop already exists.
    """
    flags = video_host_flags(hostable, embed_supported, native=native,
                             captions=captions, kind=kind)
    if flags is None:
        return ""
    return (
        "(function () {\n"
        "  window.jawnosVideoHost = " + json.dumps(kind) + ";\n"
        "  window.JawnDesktop = window.JawnDesktop || {};\n"
        "  window.JawnDesktop.videoHost = " + json.dumps(flags) + ";\n"
        "})();\n"
    )


# ---- the video_embed request ------------------------------------------------
# The page asks the shell to place a native child QWebEngineView over #video:
#
#   {action: "video_embed", op: "show", src: "/play?track=...",
#    rect: {x, y, width, height}, dpr: 1.0, id?: ...}
#   {action: "video_embed", op: "rect", rect: {...}, dpr: 1.0}
#   {action: "video_embed", op: "hide"}
#   {action: "video_embed", op: "control", play?, muted?, volume?, currentTime?}
#
# The shell trusts nothing but geometry: values are finite numbers, the rect is
# clamped, and src must be a same-origin relative /play (or /file_open) path.
# The tiny page the child loads carries only a <video>, so the profile's session
# cookie and the page's own /play route keep working without a new route.

VIDEO_EMBED_OPS = ("show", "rect", "hide", "control")

# The only paths a child may load. /play is the stream; /file_open answers the
# seek-preview frames, which are not embedded today but are harmless to allow.
VIDEO_EMBED_SRC_PREFIXES = ("/play", "/file_open")

# A child view larger than this is a bug or a hostile page, not a video.
VIDEO_EMBED_MAX_EDGE = 16384


def _finite(value):
    """A float from a page-supplied value, or None. Never raises."""
    if isinstance(value, bool):
        return None
    try:
        number = float(value)
    except (TypeError, ValueError):
        return None
    return number if math.isfinite(number) else None


def video_embed_src(src):
    """The validated same-origin stream path, or None.

    Only an absolute path beginning with /play or /file_open is accepted. A
    scheme, a host, a protocol-relative //host, a backslash, or an embedded
    newline is refused, so the child can never be pointed at another origin.
    """
    if not isinstance(src, str):
        return None
    path = src.strip()
    if not path or len(path) > 4096:
        return None
    if not path.startswith("/") or path.startswith("//"):
        return None
    if any(ch in path for ch in ("\\", "\x00", "\r", "\n")):
        return None
    parsed = urlparse(path)
    if parsed.scheme or parsed.netloc:
        return None
    route = parsed.path or ""
    for prefix in VIDEO_EMBED_SRC_PREFIXES:
        if route == prefix or route.startswith(prefix + "/"):
            return path
    return None


def video_embed_rect(rect, dpr=1.0, bounds=None, zoom=1.0):
    """Map a page getBoundingClientRect() into (x, y, width, height), or None.

    The rect arrives in CSS pixels; a Qt widget's geometry is in
    device-independent pixels. At zoom factor z one CSS pixel is z DIP, so the
    rect is scaled by ``zoom`` before placement. ``dpr`` still does not scale:
    a 2x screen's DIP geometry already accounts for the display ratio.

    Bad shapes (not a dict, missing keys, NaN/Infinity, zero or negative size,
    a nonsense dpr or zoom) return None. Positions may be negative (a partly
    scrolled picture); edges and size are clamped to the sane maximum. When
    ``bounds`` (the main view's width, height) is given, the rect is clipped to
    it after scaling.
    """
    if not isinstance(rect, dict):
        return None
    # An absent dpr is fine; a present but nonsense one is refused.
    if dpr is not None:
        ratio = _finite(dpr)
        if ratio is None or ratio <= 0:
            return None
    if zoom is not None:
        factor = _finite(zoom)
        if factor is None or factor <= 0:
            return None
    else:
        factor = 1.0
    x = _finite(rect.get("x"))
    y = _finite(rect.get("y"))
    width = _finite(rect.get("width"))
    height = _finite(rect.get("height"))
    if x is None or y is None or width is None or height is None:
        return None
    if width <= 0 or height <= 0:
        return None
    x *= factor
    y *= factor
    width *= factor
    height *= factor
    limit = float(VIDEO_EMBED_MAX_EDGE)
    x = max(-limit, min(limit, x))
    y = max(-limit, min(limit, y))
    width = min(limit, width)
    height = min(limit, height)
    if bounds is not None:
        try:
            max_w, max_h = float(bounds[0]), float(bounds[1])
        except (TypeError, ValueError, IndexError):
            max_w = max_h = limit
        if max_w <= 0 or max_h <= 0:
            return None
        if x >= max_w or y >= max_h:
            return None
        width = min(width, max_w - max(0.0, x))
        height = min(height, max_h - max(0.0, y))
    left = int(round(x))
    top = int(round(y))
    out_w = int(round(width))
    out_h = int(round(height))
    if out_w <= 0 or out_h <= 0:
        return None
    return (left, top, out_w, out_h)


def video_embed_html(src):
    """The child page: one <video>, same-origin base, nothing else.

    Loaded with QWebEnginePage.setHtml(html, QUrl(manager_origin)), so the
    relative /play path resolves against the Manager and the profile's session
    cookie rides along. No script, no Manager SPA, no bridge.
    """
    if not isinstance(src, str) or not src:
        return ""
    safe = htmlmod.escape(src, quote=True)
    return (
        "<!doctype html><html><head><meta charset=\"utf-8\">"
        "<style>html,body{margin:0;padding:0;height:100%;background:#000;"
        "overflow:hidden}video{width:100%;height:100%;object-fit:contain;"
        "background:#000}</style></head><body>"
        "<video id=\"jawnos-video\" autoplay playsinline src=\"" + safe + "\">"
        "</video></body></html>"
    )


def video_embed_control_js(message):
    """JavaScript for one control message, or None when it carries nothing.

    Only booleans and finite numbers become script; anything else is dropped
    rather than interpolated, so a page cannot inject into the child. Volume is
    clamped to 0..1 and the position to a day, matching what a media element
    accepts.
    """
    if not isinstance(message, dict):
        return None
    parts = []
    current = _finite(message.get("currentTime"))
    if current is not None:
        parts.append("v.currentTime=%.3f;" % max(0.0, min(86400.0, current)))
    volume = _finite(message.get("volume"))
    if volume is not None:
        parts.append("v.volume=%.4f;" % max(0.0, min(1.0, volume)))
    muted = message.get("muted")
    if isinstance(muted, bool):
        parts.append("v.muted=%s;" % ("true" if muted else "false"))
    play = message.get("play")
    if isinstance(play, bool):
        if play:
            parts.append(
                "var p=v.play();if(p&&p.catch){p.catch(function(){});}")
        else:
            parts.append("try{v.pause();}catch(e){}")
    if not parts:
        return None
    return (
        "(function(){var v=document.getElementById(\"jawnos-video\");"
        "if(!v){return;}" + "".join(parts) + "})();"
    )


# ---- the app's own identity -------------------------------------------------
# The manager is app-only: a browser has no key, so it cannot prove it is the
# installed app. The desktop app holds an Ed25519 key of its own (0600 in the
# config dir) and signs the server's challenge with it. The key never leaves
# the process except as a public half, so the page -- and any script running in
# it -- can ask for a signature but cannot copy the key.

def app_key_path():
    return os.path.join(core.config_dir(), "app_ed25519.pem")


def app_private_key():
    """Load the desktop app key, creating it at 0600 the first time."""
    from cryptography.hazmat.primitives import serialization
    from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey

    path = app_key_path()
    try:
        with open(path, "rb") as fh:
            data = fh.read()
        key = serialization.load_pem_private_key(data, password=None)
        if isinstance(key, Ed25519PrivateKey):
            try:
                os.chmod(path, 0o600)
            except OSError:
                pass
            return key
    except (OSError, ValueError, TypeError):
        pass
    key = Ed25519PrivateKey.generate()
    data = key.private_bytes(
        serialization.Encoding.PEM,
        serialization.PrivateFormat.PKCS8,
        serialization.NoEncryption(),
    )
    os.makedirs(os.path.dirname(path), exist_ok=True)
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        # Another window won the race (or a left-over file is unreadable). Do
        # not recurse: read that file once, and fail loudly if it is not a key.
        with open(path, "rb") as fh:
            return serialization.load_pem_private_key(fh.read(), password=None)
    with os.fdopen(fd, "wb") as fh:
        fh.write(data)
    return key


def app_public_pem():
    from cryptography.hazmat.primitives import serialization

    return app_private_key().public_key().public_bytes(
        serialization.Encoding.PEM,
        serialization.PublicFormat.SubjectPublicKeyInfo,
    ).decode("ascii")


def app_sign_b64(message_b64):
    """Sign the base64 message the page handed over; return base64(raw sig)."""
    raw = base64.b64decode(message_b64 or "")
    return base64.b64encode(app_private_key().sign(raw)).decode("ascii")


# ---- the RTC sidecar -------------------------------------------------------
# An engine with no RTCPeerConnection (WebKitGTK on Debian, measured) cannot
# carry a call in its own view. The page posts {action:"rtc_sidecar",
# call:<id>} instead of opening a peer connection; the shell answers by
# spawning this install's Qt entry with --call <id>, and the Qt shell's page
# hook joins the call there: a plain id is a screening Connect me
# (window.jawnosConnectMe), a JSON spec {"kind":"mesh",handle,room,ticket}
# is a junderground mesh join (window.jawnosJoinCall). The sidecar is a
# sibling process on the shared Qt profile, so the session cookie and the
# app key ride along exactly as in Browse.

def sidecar_argv(call):
    """The Qt sidecar command for one call, or None when there is no entry."""
    from . import engine
    launcher = engine.desktop_launcher()
    if not launcher:
        return None
    return launcher + ["--engine", "qt", "--call", str(call or "")[:200]]


def browse_launcher():
    """The jawnos-browse entry beside this package, or one on PATH.

    A copy whose executable bit did not survive a copy is still runnable with
    this interpreter, so an installed tree keeps working through an update."""
    candidates = [
        os.path.join(DESKTOP_DIR, "jawnos-browse"),
        shutil.which("jawnos-browse"),
    ]
    for candidate in candidates:
        # Windows has no executable bit; os.access(X_OK) is not the test there.
        if (not IS_WINDOWS and candidate and os.path.isfile(candidate)
                and os.access(candidate, os.X_OK)):
            return [candidate]
    for candidate in candidates:
        if candidate and os.path.isfile(candidate):
            if IS_WINDOWS:
                python = sys.executable or "python.exe"
                windowless = os.path.join(os.path.dirname(python), "pythonw.exe")
                if os.path.isfile(windowless):
                    python = windowless
                return [python, candidate]
            return [sys.executable or "python3", candidate]
    return None
