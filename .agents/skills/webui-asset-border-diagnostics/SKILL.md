---
name: webui-asset-border-diagnostics
description: Diagnose unexpected borders, white frames or colours on the live JawnOS WebUI with read-only Qt DevTools queries, including color-less CSS border declarations and the WebP icon-mirror cache.
---

# WebUI border and icon-asset diagnostics

Use when the live JawnOS WebUI shows borders or colours the person did not expect
(for example "some buttons have white borders, some don't"). Get the computed styles
and the loaded asset from the real Qt WebEngine page first; screenshots are the
evidence, not the diagnosis.

## Send a read-only JS query

The Qt DevTools probe evaluates one expression per `--expr`. Shell quoting through
ssh is fragile; write the JS locally, base64 it, and run it on the laptop:

```sh
B=$(base64 -w0 /tmp/q.js)
perl scripts/remote_machine.pl ssh laptop "node ~/jawnos/scripts/desktop_webui_probe.js 9222 --json --expr \"eval(atob('$B'))\""
```

The `remote-machine` skill resolves the laptop's current address from the roster by signatorial.

The answer is `record.expr[0].value`, capped at 4000 characters, so return a compact
summary (counts, groups, a few samples) per call. Every `--expr` is read-only.

## 1. Classify the border that is actually painted

Query visible elements with computed `borderTopWidth`, `borderTopStyle`,
`borderTopColor`, `outline*`, `boxShadow`, `backgroundColor`, `color`, `borderRadius`,
`getBoundingClientRect()`, class and text; group by tag+class. Test a "white" border
by border-colour luminance (>= 160), not a CSS keyword. Also read the custom properties:

```js
['--ink','--ink-muted','--line','--button_border','--button_border_colour','--window_border_colour']
  .map(k => [k, getComputedStyle(document.body).getPropertyValue(k)])
```

Filter to controls with `cursor:pointer`, role=button, `button`/`a`/`input`, or a class
matching `btn|button|action|toggle|tab|chip|pill`.

Facts about the JawnOS theme system:

- `border: solid` or `border-width: 2px` **without a border-color** uses `currentColor`.
  In dark theme `--ink` is `#d4d4d4` (near white), so the edge looks white. Designed
  theme borders name `border-color: var(--line)` (dark `#505053` in the laptop theme).
- The global `:where(...)` Button Border rule in `public/css/universal.css` sets
  `border-color: var(--button_border_colour, var(--line))` for `button`, `.ui-button`,
  `.window_toggle`, `img.hover`, `img[hint]`, `img[class*="thumb"]`, `img[class*="icon"]`
  and similar. A component's own non-zero-specificity `border: solid` shorthand can
  override its colour.
- Known color-less inline borders in templates: `templates/appointment_details.html.ep:25`
  (`style="border:solid;"` on `.appointment_detail`),
  `templates/apps/transaction/options.html.ep:28` (`td style="border:solid;float:right;"`),
  `templates/apps/evaluation.html.ep:14` (`border:solid;border-width:2px`). A white edge
  there is a missing `var(--line)`, not the Button Border setting.
- The taskbar battery glyph (`border: 2px solid var(--ink, currentColor)`) is an
  intentional ink-coloured outline; do not report it as a bug.

To see which rules matched, walk `document.styleSheets` (recursing `cssRules`), test
`el.matches(selector)` for each comma part, and collect rules whose `style.cssText`
mentions `border`. Cross-origin sheets throw — skip them.

## 2. When the white edge is inside an image (WebP icon mirror)

If an icon button's computed border is dark (`--line`) yet the screenshot shows a bright
ring inset from the element edge, inspect the image, not CSS:

- Check `img.naturalWidth`/`naturalHeight` against the source SVG (icon-set SVGs are
  512x512). A `128x128` natural size is the WebP sidecar mirror.
- Compare the HTTP cache with `fetch(url,{cache:'force-cache'})` and
  `fetch(url,{cache:'no-store'})` in page JS. A `RIFF....WEBP` response comes from
  `~/.president/asset_webp`; a stale or mis-rendered sidecar can differ from the current
  SVG. The browser can hold a mix, so some icon buttons have the frame and others do not
  (SVG-cached ones look clean); a reload makes them all take the mirror.
- Inspect the WebP alpha: an opaque white corner where the SVG is transparent is the
  classic `scripts/optimize_images.pl` bug. ImageMagick applies `-background none` at
  decode time, so it must come **before** the SVG input; putting it after lets the SVG
  rasterize on white and the plate's inset rounded corners become a white frame. The
  fix passes pre-input flags through `encode()` and includes a raster-recipe marker in
  the SVG cache fingerprint so old sidecars rebuild on the next `--webp-cache-only`
  pass. A clipped plate (`clip-path`) additionally needs a clipPath-aware rasterizer:
  ImageMagick's internal SVG renderer ignores `clip-path`, so `scripts/optimize_images.pl`
  uses `rsvg-convert` or `gdk-pixbuf-thumbnailer` for clipped SVGs and keys the
  signature to the chosen tool (`svg-raster-2-<tool>`). `lib/JawnOS.pm`
  (`negotiate_public_webp`) serves the mirror when the request's `Accept` includes
  `image/webp`.
- The icon-set SVGs themselves carry `stroke="rgba(255,255,255,0.22)" stroke-width="3"`
  on the plate rect — a faint rim, not an opaque white border. Do not confuse it with
  the white-corner mirror.
- Refresh path: `perl scripts/optimize_images.pl --webp-cache ~/.president/asset_webp
  --webp-cache-only --min-bytes 0`; the pull hook (`JAWNOS_WEBP_REFRESH`) runs the
  same pass after a landing.
- The WebP response must carry the sidecar's own `ETag` and `Last-Modified`, not the
  static source's (`lib/JawnOS.pm` `negotiate_public_webp`). Otherwise a browser
  revalidates a rebuilt mirror against the unchanged SVG and keeps the old
  white-corner WebP. Check with `curl -sk -H 'Accept: image/webp' -D - -o /dev/null URL`
  and the page's `fetch(url,{cache:'force-cache'})`. A conditional request with
  the old source validator must return 200 WebP, not a 304 from the static
  handler; `negotiate_public_webp` re-evaluates the conditional on the sidecar
  (including the 304 path), resolving the source from the decoded URL path — a
  name like `Mr. President.svg` arrives percent-encoded; such an icon alone can
  keep the white frame after the rest refresh. A reload alone won't repair a
  cache entry keyed to the source's validators.

## 3. Pixel sanity checks

- The CDP page screenshot is the viewport in CSS pixels (for example 1920x1015).
  Elements below it, or clipped by an `overflow:scroll` ancestor, still return
  `getBoundingClientRect()` coordinates outside the painted area. Use `elementFromPoint`
  and ancestor rects/overflow before concluding a border is on screen.
- Sample real pixels with ImageMagick (`convert img -crop ... txt:-`) rather than a
  coarse threshold map. `convert ... rgb:-` flattens transparent pixels onto white;
  read `rgba`/alpha explicitly.
- Read-only only: no clicking, no opening an appointment or centre view, no state writes.
