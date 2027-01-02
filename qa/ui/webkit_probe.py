#!/usr/bin/env python3
"""Load the QA manager in Qt WebEngine, the desktop's engine.

The file keeps its old name so existing QA commands keep working; the engine is
Qt WebEngine (PySide6), the same engine the desktop app uses.

    xvfb-run -a python3 webkit_probe.py <url> <out.json> [--width N] [--height N] [--geometry FILE]

--geometry FILE also writes the element geometry JSON (every element in document
order: i, selector, tag, id, cls, x, y, w, h from getBoundingClientRect, rounded
to 0.1 px) for scripts/jawn_web_placement.pl to diff against the jawn-web probe.
--width/--height set the view size (default 1280x900).

The QA instance runs with `live`, so a loopback request is the machine in
someone's hands and opens the manager without a cookie. The self-signed
certificate is accepted for the house's page through Qt's `certificateError`
signal; Qt then retries the load itself, so the old WebKit reload dance is gone.

A failed load reports what the view actually saw (`events`) so a fence or
engine problem reads as itself instead of a bare "timeout".

The probe also writes a PNG of the loaded page to `<outdir>/shots/<page>.png`
and names it in the report's `screenshot` key, beside the Chromium probe's
screenshots.
"""

import json
import os
import sys
from urllib.parse import urlparse

# The QA host may be XFCE/GNOME, where Qt otherwise loads its GTK platform
# theme (and libgtk) into the process. This is a Qt-only probe.
os.environ.setdefault("QT_QPA_PLATFORMTHEME", "generic")
os.environ.setdefault(
    "QTWEBENGINE_CHROMIUM_FLAGS",
    "--disable-gpu --no-sandbox --disable-dev-shm-usage")
os.environ.setdefault("QTWEBENGINE_DISABLE_SANDBOX", "1")

try:
    from PySide6.QtCore import QCoreApplication, QTimer, Qt, QUrl
    from PySide6.QtGui import QColor
    from PySide6.QtWidgets import QApplication
    from PySide6.QtWebEngineCore import QWebEnginePage
    from PySide6.QtWebEngineWidgets import QWebEngineView
    try:
        from PySide6.QtWebEngineCore import QWebEnginePermission as Permission
    except Exception:  # noqa: BLE001
        Permission = None
except Exception as exc:  # noqa: BLE001
    print("webkit_probe: PySide6 Qt WebEngine is required: %s" % exc,
          file=sys.stderr)
    raise SystemExit(2)

PROBE = r"""(() => {
    const vis = el => !!(el.offsetWidth || el.offsetHeight || el.getClientRects().length);
    const q = s => [...document.querySelectorAll(s)].filter(vis);
    const name = el => ((el.innerText || '').trim() || el.getAttribute('aria-label')
        || el.getAttribute('title') || el.getAttribute('hint') || el.getAttribute('alt') || '');
    const buttons = q('button,[role="button"]');
    const inputs = q('input:not([type=hidden]),select,textarea');
    const links = q('a,button,[role="button"]');
    const rectOf = el => { const r = el.getBoundingClientRect();
        return [Math.round(r.left), Math.round(r.top), Math.round(r.width), Math.round(r.height)]; };
    const selectorOf = el => {
        if (el.id) { return '#' + el.id; }
        const parts = [];
        let node = el;
        while (node && node.nodeType === 1 && parts.length < 3) {
            let part = node.tagName.toLowerCase();
            const cls = typeof node.className === 'string' && node.className.trim()
                ? node.className.trim().split(/\s+/)[0].replace(/[^A-Za-z0-9_-]/g, '') : '';
            if (cls) { part += '.' + cls; }
            const parent = node.parentElement;
            if (parent) { part += ':nth-child(' + (Array.prototype.indexOf.call(parent.children, node) + 1) + ')'; }
            parts.unshift(part);
            node = parent;
        }
        return parts.join(' > ');
    };
    const helpNear = el => {
        let out = '';
        const ids = (el.getAttribute('aria-describedby') || '').trim();
        for (const id of (ids ? ids.split(/\s+/) : [])) {
            const d = id && document.getElementById(id);
            if (d) { out += ' ' + (d.innerText || d.textContent || ''); }
        }
        const dataHelp = el.getAttribute('data-help');
        if (dataHelp) { out += ' ' + dataHelp; }
        const scope = el.parentElement || el;
        const near = scope.querySelector('.help, .hint, .help-text, [data-help]');
        if (near && near !== el && !near.contains(el)) { out += ' ' + (near.innerText || near.textContent || ''); }
        return out.replace(/\s+/g, ' ').trim();
    };
    const controls = q('button,[role="button"],input:not([type=hidden]),select,textarea,a').slice(0, 400)
        .map(el => ({
            selector: selectorOf(el), tag: el.tagName.toLowerCase(), rect: rectOf(el),
            name: name(el).replace(/\s+/g, ' ').trim(),
            placeholder: el.getAttribute('placeholder') || '',
            title: el.getAttribute('title') || '',
            description: helpNear(el),
        }));
    const nameSeen = {}, descSeen = {};
    for (const c of controls) {
        if (c.name) { const k = c.name.toLowerCase(); nameSeen[k] = (nameSeen[k] || 0) + 1; }
        if (c.description) { const k = c.description.toLowerCase(); descSeen[k] = (descSeen[k] || 0) + 1; }
    }
    const totalChars = controls.reduce((s, c) => s + c.description.length, 0);
    const maxChars = controls.reduce((m, c) => Math.max(m, c.description.length), 0);
    const parseColor = raw => {
        const m = /rgba?\(\s*([\d.]+)[,\s]+([\d.]+)[,\s]+([\d.]+)(?:[,\s/]+([\d.]+))?\s*\)/.exec(String(raw || ''));
        if (!m) { return null; }
        const a = m[4] === undefined ? 1 : parseFloat(m[4]);
        return a > 0 ? { r: Math.round(+m[1]), g: Math.round(+m[2]), b: Math.round(+m[3]), a } : null;
    };
    const toHex = c => '#' + [c.r, c.g, c.b].map(v => (v < 16 ? '0' : '') + Math.max(0, Math.min(255, v)).toString(16)).join('');
    const toHsl = c => {
        const r = c.r / 255, g = c.g / 255, b = c.b / 255;
        const max = Math.max(r, g, b), min = Math.min(r, g, b), l = (max + min) / 2, d = max - min;
        let h = 0, s = 0;
        if (d > 0) {
            s = l > 0.5 ? d / (2 - max - min) : d / (max + min);
            h = max === r ? ((g - b) / d + (g < b ? 6 : 0))
                : max === g ? ((b - r) / d + 2) : ((r - g) / d + 4);
            h *= 60;
        }
        return { h: Math.round(h), s: Math.round(s * 1000) / 1000, l: Math.round(l * 1000) / 1000 };
    };
    const colorMap = new Map(), bgCounts = new Map(), textCounts = new Map(), borderCounts = new Map();
    const bump = (m, raw) => { const c = parseColor(raw); if (c) { const v = toHex(c); m.set(v, (m.get(v) || 0) + 1); } };
    const addColor = raw => {
        const c = parseColor(raw);
        if (!c) { return; }
        const value = toHex(c);
        let e = colorMap.get(value);
        if (!e) {
            const hsl = toHsl(c);
            e = { value, count: 0, hue: hsl.h, saturation: hsl.s, lightness: hsl.l, neutral: hsl.s <= 0.15 ? 1 : 0 };
            colorMap.set(value, e);
        }
        e.count++;
    };
    const most = m => { let best = null, n = 0; for (const [k, v] of m) { if (v > n) { best = k; n = v; } } return best; };
    const luminance = raw => {
        const c = parseColor(raw) || { r: 255, g: 255, b: 255 };
        const ch = [c.r, c.g, c.b].map(v => { const x = v / 255;
            return x <= 0.03928 ? x / 12.92 : Math.pow((x + 0.055) / 1.055, 2.4); });
        return 0.2126 * ch[0] + 0.7152 * ch[1] + 0.0722 * ch[2];
    };
    const contrastOf = (a, b) => { const la = luminance(a), lb = luminance(b);
        return Math.round(((Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05)) * 100) / 100; };
    const effectiveBg = el => {
        let node = el;
        while (node && node.nodeType === 1) {
            const c = getComputedStyle(node).backgroundColor;
            if (parseColor(c)) { return c; }
            node = node.parentElement;
        }
        return 'rgb(255, 255, 255)';
    };
    const visibleEls = [document.body].concat(Array.prototype.slice.call(document.querySelectorAll('body *')))
        .filter(el => el && vis(el)).slice(0, 400);
    const pairs = [];
    for (const el of visibleEls) {
        const cs = getComputedStyle(el);
        addColor(cs.color); addColor(cs.backgroundColor);
        bump(textCounts, cs.color); bump(bgCounts, cs.backgroundColor);
        if (parseFloat(cs.borderTopWidth) > 0 && cs.borderTopStyle && cs.borderTopStyle !== 'none') {
            addColor(cs.borderColor); bump(borderCounts, cs.borderColor);
        }
        if (cs.outlineStyle && cs.outlineStyle !== 'none') { addColor(cs.outlineColor); }
        if ((el.innerText || '').trim()) {
            const bg = effectiveBg(el);
            pairs.push({ fg: cs.color, bg, ratio: contrastOf(cs.color, bg), selector: selectorOf(el) });
        }
    }
    const colors = Array.from(colorMap.values()).sort((a, b) => b.count - a.count);
    const distinct = colors.length;
    const satList = colors.map(c => c.saturation);
    const hueList = colors.filter(c => !c.neutral).map(c => c.hue);
    const accentColor = colors.filter(c => !c.neutral).sort((a, b) => b.saturation - a.saturation || b.count - a.count)[0];
    pairs.sort((a, b) => a.ratio - b.ratio);
    const contrastPairs = pairs.slice(0, 3).map(p => ({ foreground: p.fg, background: p.bg, ratio: p.ratio, selector: p.selector }));
    const focusVisible = (() => {
        let checked = false, found = false;
        for (const sheet of Array.from(document.styleSheets || [])) {
            let rules;
            try { rules = sheet.cssRules; } catch (e) { continue; }
            if (!rules) { continue; }
            checked = true;
            for (const rule of Array.from(rules)) {
                if (/:focus-visible\b/.test((rule.selectorText || '') + ' ' + (rule.cssText || ''))) { found = true; }
            }
        }
        return checked ? found : null;
    })();
    const help = {
        controls, count: controls.length,
        withHelp: controls.filter(c => c.description).length,
        totalChars, maxChars,
        avgChars: controls.length ? Math.round((totalChars / controls.length) * 10) / 10 : 0,
        duplicateNames: controls.filter(c => c.name && nameSeen[c.name.toLowerCase()] > 1).length,
        duplicateDescriptions: controls.filter(c => c.description && descSeen[c.description.toLowerCase()] > 1).length,
        duplicateLabelHelp: controls.filter(c => c.name && c.description && c.name.toLowerCase() === c.description.toLowerCase()).length,
    };
    const palette = {
        colors, distinct,
        neutralRatio: distinct ? Math.round((colors.filter(c => c.neutral).length / distinct) * 1000) / 1000 : 0,
        saturation: { mean: satList.length ? Math.round((satList.reduce((s, v) => s + v, 0) / satList.length) * 1000) / 1000 : 0,
            max: satList.length ? Math.max.apply(null, satList) : 0 },
        hueSpread: { count: hueList.length, min: hueList.length ? Math.min.apply(null, hueList) : null,
            max: hueList.length ? Math.max.apply(null, hueList) : null },
        background: most(bgCounts), text: most(textCounts), border: most(borderCounts),
        accent: accentColor ? accentColor.value : null,
        contrast: { min: contrastPairs.length ? contrastPairs[0].ratio : null, pairs: contrastPairs },
        focusVisible,
    };
    return {
        help,
        palette,
        title: document.title,
        url: location.href,
        hasMenu: !!document.getElementById('start_menu_toggle'),
        buttons: buttons.length,
        unlabeled: buttons.filter(b => !name(b)).length,
        inputs: inputs.length,
        unlabeledInputs: inputs.filter(i => !((i.labels && i.labels.length)
            || i.getAttribute('aria-label') || i.getAttribute('placeholder')
            || i.getAttribute('title'))).length,
        imgsNoAlt: q('img').filter(i => !i.getAttribute('alt')).length,
        smallTargets: links.filter(e => { const r = e.getBoundingClientRect();
            return r.width > 0 && (r.width < 24 || r.height < 24); }).length,
        overflow: document.documentElement.scrollWidth > window.innerWidth + 2,
        nodes: document.querySelectorAll('*').length,
        budgetLight: (() => {
            // The appointment view's light is rendered by core pages that never
            // open the Budget app, so both the handler and budgetLight() must be
            // in the core bundle. Bound in a lazy chunk, every click before the
            // Budget app was opened did nothing (v0.1.1810). This asks the real
            // engine, on a page nothing has opened, whether the click reaches
            // the route at all.
            const out = { defined: typeof budgetLight === 'function', handled: false };
            if (!out.defined) { return out; }
            const calls = [];
            const ajax = jQuery.ajax;
            const setter = window.settingSetter;
            jQuery.ajax = function (o) {
                calls.push(o && o.url);
                return { done: function () { return this; },
                    fail: function () { return this; },
                    always: function () { return this; } };
            };
            window.settingSetter = function () {};
            try {
                jQuery('body').append('<span id="qa_probe_light" class="budget_light" app="__qa_probe__" circumstance="duration"></span>'
                    + '<div id="qa_probe_panel" class="budget_current_information" app="__qa_probe__"></div>');
                jQuery('#qa_probe_light').trigger('click');
                out.handled = calls.indexOf('/manager/budget/current_information') !== -1;
            } catch (e) {
                out.error = String(e);
            } finally {
                jQuery.ajax = ajax;
                window.settingSetter = setter;
                jQuery('#qa_probe_light, #qa_probe_panel').remove();
            }
            return out;
        })()
    };
})()"""

GEOMETRY_JS = r"""(() => {
    const r1 = v => Math.round(v * 10) / 10;
    const selectorOf = el => {
        const tag = el.tagName.toLowerCase();
        if (el.id) { return tag + '#' + el.id; }
        const cls = (typeof el.className === 'string' && el.className.trim())
            ? el.className.trim().split(/\s+/)[0] : '';
        if (cls) { return tag + '.' + cls; }
        const parent = el.parentElement;
        const idx = parent ? (Array.prototype.indexOf.call(parent.children, el) + 1) : 1;
        return tag + ':nth-of-type(' + idx + ')';
    };
    const geometry = Array.prototype.slice.call(document.querySelectorAll('*')).map((el, i) => {
        const r = el.getBoundingClientRect();
        return { i, selector: selectorOf(el), tag: el.tagName.toLowerCase(),
            id: el.getAttribute('id') || '', cls: el.getAttribute('class') || '',
            x: r1(r.left), y: r1(r.top), w: r1(r.width), h: r1(r.height) };
    });
    return { engine: 'qtwebengine', page: location.href,
        viewport: { width: window.innerWidth, height: window.innerHeight }, geometry };
})()"""


def parse_cli(argv):
    """<url> <out.json> with optional --width N --height N --geometry FILE."""
    url = out = geometry = None
    width, height = 1280, 900
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("--width", "--height", "--geometry"):
            if i + 1 >= len(argv):
                raise SystemExit(f"webkit_probe: {arg} wants a value")
            value = argv[i + 1]
            if arg == "--width":
                width = int(value)
            elif arg == "--height":
                height = int(value)
            else:
                geometry = value
            i += 2
            continue
        if arg.startswith("--"):
            raise SystemExit(f"webkit_probe: unknown option {arg}")
        if url is None:
            url = arg
        elif out is None:
            out = arg
        else:
            raise SystemExit(f"webkit_probe: unexpected argument {arg}")
        i += 1
    return url, out, width, height, geometry


def _accept_certificate(error):
    """Accept the house's self-signed certificate when Qt lets us override it."""
    try:
        if hasattr(error, "isOverridable") and not error.isOverridable():
            return False
        # Qt 6.8 spells it acceptCertificate(); older bindings used accept().
        if hasattr(error, "acceptCertificate"):
            error.acceptCertificate()
        else:
            error.accept()
        return True
    except Exception:  # noqa: BLE001
        return False


def _grant_permissions(page):
    """Grant the microphone/camera requests the manager page makes."""
    if Permission is not None and hasattr(page, "permissionRequested"):
        enum = getattr(Permission, "PermissionType", None)
        if enum is None:
            enum = getattr(Permission, "Feature", Permission)
        granted = set()
        for name in ("MediaAudioCapture", "MediaVideoCapture",
                     "MediaAudioVideoCapture"):
            value = getattr(enum, name, None)
            if value is not None:
                granted.add(value)

        def decide(permission):
            try:
                if permission.permissionType() in granted:
                    permission.grant()
                else:
                    permission.deny()
            except Exception:  # noqa: BLE001
                pass

        page.permissionRequested.connect(decide)
        return

    granted = set()
    for name in ("MediaAudioCapture", "MediaVideoCapture",
                 "MediaAudioVideoCapture"):
        value = getattr(QWebEnginePage.Feature, name, None)
        if value is not None:
            granted.add(value)

    def decide_legacy(origin, feature):
        policy = (QWebEnginePage.PermissionPolicy.PermissionGrantedByUser
                  if feature in granted else
                  QWebEnginePage.PermissionPolicy.PermissionDeniedByUser)
        page.setFeaturePermission(origin, feature, policy)

    page.featurePermissionRequested.connect(decide_legacy)


def main() -> int:
    url, out, width, height, geometry = parse_cli(sys.argv[1:])
    if url is None or out is None:
        print("usage: webkit_probe.py <url> <out.json> [--width N] [--height N] [--geometry FILE]",
              file=sys.stderr)
        return 2
    state = {"done": False, "load": "none", "url": url, "errors": [],
             "events": [], "tls": 0, "probed": False}

    def note(what, detail=""):
        state["events"].append(f"{what}: {detail}" if detail else what)
        del state["events"][:-10]

    try:
        QCoreApplication.setAttribute(Qt.ApplicationAttribute.AA_ShareOpenGLContexts)
    except Exception:  # noqa: BLE001
        pass
    app = QApplication.instance() or QApplication([sys.argv[0]])
    app.setApplicationName("jawnos-qa-probe")

    view = QWebEngineView()
    view.resize(width, height)
    page = view.page()
    page.setBackgroundColor(QColor("black"))
    _grant_permissions(page)

    def screenshot(result):
        try:
            outdir = os.path.dirname(os.path.abspath(out)) or "."
            shots = os.path.join(outdir, "shots")
            os.makedirs(shots, exist_ok=True)
            slug = urlparse(url).path.strip("/").replace("/", "-") or "page"
            path = os.path.join(shots, slug + ".png")
            if view.grab().save(path):
                result.setdefault("screenshot", path)
        except Exception as exc:  # noqa: BLE001
            result.setdefault("screenshot_error", str(exc))

    def finish(result):
        if state["done"]:
            return
        state["done"] = True
        result.setdefault("engine", "qtwebengine")
        result.setdefault("events", state["events"])
        result.setdefault("errors", state["errors"])
        try:
            with open(out, "w") as fh:
                json.dump(result, fh)
        except Exception as exc:  # noqa: BLE001
            print(f"webkit_probe: cannot write {out}: {exc}", file=sys.stderr)
        app.quit()

    def on_tls(error):
        try:
            failing = error.url().toString() if hasattr(error, "url") else ""
        except Exception:  # noqa: BLE001
            failing = ""
        host = urlparse(failing).hostname or ""
        state["tls"] += 1
        note("tls-error", f"{host or '?'}")
        if state["tls"] > 3:
            note("tls", "certificate refused after retries")
            return False
        if _accept_certificate(error):
            note("tls-accepted", host or "?")
            return True
        note("tls", "certificate refused")
        return False

    def on_js(result):
        try:
            data = result if isinstance(result, dict) else json.loads(result)
        except Exception as exc:  # noqa: BLE001
            finish({"error": f"javascript probe failed: {exc}",
                    "url": page.url().toString()})
            return
        data["engine"] = "qtwebengine"
        data["load"] = state["load"]
        data["errors"] = list(state["errors"])
        if geometry:
            page.runJavaScript("JSON.stringify(" + GEOMETRY_JS + ")",
                               lambda res: on_geometry(res, data))
        else:
            screenshot(data)
            finish(data)

    def on_geometry(result, data):
        try:
            geo = result if isinstance(result, dict) else json.loads(result)
            geo["engine"] = "qtwebengine"
            geo["width"] = width
            geo["height"] = height
            geo.setdefault("page", page.url().toString())
            with open(geometry, "w") as fh:
                json.dump(geo, fh)
        except Exception as exc:  # noqa: BLE001
            data["geometry_error"] = str(exc)
        screenshot(data)
        finish(data)

    def on_timeout():
        if state["done"]:
            return
        finish({
            "error": "timeout",
            "reason": (f"no load finished in 45s (load={state['load']}, "
                       f"tls-errors={state['tls']}, url={page.url().toString() or url})"),
            "url": page.url().toString() or "",
        })

    def on_load(ok):
        if state["done"]:
            return
        current = page.url().toString()
        # The view's initial about:blank finishes before setUrl takes effect.
        if not current or current.startswith("about:"):
            return
        if not ok:
            state["errors"].append(f"load-failed ({current})")
            note("load-failed", current)
            return
        if state["probed"]:
            return
        if current != state["url"] and not current.startswith(state["url"]):
            return
        state["probed"] = True
        state["load"] = "finished"
        note("finished", current)
        # Qt hands back an object as an empty string; JSON.stringify gives the
        # same JSON shape the WebKit probe read with to_json(0).
        QTimer.singleShot(1500, lambda: page.runJavaScript(
            "JSON.stringify(" + PROBE + ")", on_js))

    page.certificateError.connect(on_tls)
    page.loadStarted.connect(lambda: note("load-started", page.url().toString()))
    page.loadFinished.connect(on_load)
    QTimer.singleShot(45000, on_timeout)

    view.show()
    view.setUrl(QUrl(url))
    app.exec()
    return 0 if state["done"] else 1


if __name__ == "__main__":
    sys.exit(main())
