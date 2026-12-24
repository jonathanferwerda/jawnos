# Internet, usage and the session shell — build contract

Frozen for the first build. Native surfaces are **siblings** of the manager, never
nested inside it: a live browser cannot run inside a WebView/WebKit page, so
"Browse" opens a native window (desktop) or activity (Android).

## 1. Surfaces

| Surface | Where | Owner |
| --- | --- | --- |
| `Internet` app window | `/manager/internet`, `templates/internet/` | manager (Perl) |
| **Web** component | existing `websites`/measures pipeline, unchanged routes | manager (Perl) |
| **Browse** component | native WebKitGTK window / Android `JawnBrowserActivity` | desktop app / Android app |
| Session bar | `desktop/jawnos_desktop/shell.py` (layer-shell) | desktop app |
| App-focus watcher | `desktop/jawnos_desktop/usage.py` (Sway IPC or X11 + AT-SPI) | desktop app |
| HOME launcher | Android `JawnHomeActivity` | Android app |

The Internet window's Browse tab is a **launcher and history panel**, not an
embedded page. It calls the native bridge and falls back to `window.open`.

## 2. Launch bridge (manager page -> native browser)

The manager page calls, in order:

1. `window.JawnBrowse.open(url, mode, app, uuid)` — `mode` is `browse` or
   `measure`; `app`/`uuid` may be empty strings.
   - Desktop: the desktop app injects a `JawnBrowse` shim whose `open` posts to
     `window.webkit.messageHandlers.jawnos` with
     `{action:'browse', url, mode, app, uuid}`.
   - Android: `@JavascriptInterface` named `JawnBrowse`, attached to the
     **manager** WebView only.
2. Fallback: `window.open(url, '_blank')` if `JawnBrowse` is absent.

**Never** attach `JawnBrowse` (or any other bridge) to the browser WebView.
The desktop Browse window's only message handlers are `jawnos_measure` (measure
mode) and `jawnos_adblock` (browse mode, in its own isolated WebKit world);
neither can reach the manager.

## 3. Usage sessions

Table `usage_sessions` (per-device; no raw URL sync by default):

```
uuid, device, kind ('site'|'app'), key_name, started_at, ended_at, idle_ms,
source ('browser'|'sway'|'usage_stats'), hostname, title, url, server_time, ost
```

`started_at`/`ended_at` are epoch **milliseconds** (strings in SQLite).

### POST `/manager/usage/session`

Auth: the normal app/session gate. The caller is the installed app, so it
already holds a device key or ticket — do **not** mint a new capability token.

```
kind, key, started_at, ended_at, idle_ms?, source?, url?, title?
```

- Clamp `ended_at` to now; reject a span under 1 s or over 12 h.
- `key` is the registrable domain for `kind=site` (e.g. `facebook.com`) and the
  `app_id`/package for `kind=app`.
- Answer `{ ok: 1, uuid }`.

### GET `/manager/usage/summary?from=&to=&kind=`

```
{ from, to, kind, rows: [ { key, total_ms, sessions, last_at } ] }
```

`total_ms` subtracts `idle_ms`. Rows are ordered by `total_ms` desc.

### GET `/manager/usage/timeline?from=&to=&kind=`

```
{ from, to, kind, rows: [ { hour, key, total_ms } ] }
```

`hour` is the local hour bucket, `YYYY-MM-DDTHH`.

**Accounting rule:** site-time is the focused tab's registrable domain while the
browser is foreground and the device is not idle. App-time is the focused
Sway window's `app_id` while the session is active. Do not count background
tabs or audio-only playback as active time.

**Outside browsers.** The watcher records every focused app: Sway's IPC under
Sway, the JawnOS compositor's `list` IPC on its session, or the X server's
`_NET_ACTIVE_WINDOW` plus the focused window's `WM_CLASS` and title read with
`xprop` under X11. `--source auto` prefers the compositor or Sway when their
socket is present and otherwise uses X11. A focused compositor row that is
hidden, minimized or unmapped is not counted. When the focused app is a
browser, it also asks `scripts/accessibility_linux.pl --active` for the
address-bar URL (the same AT-SPI2 reader the Configure pill uses) and queues a
second row with `kind='site'` and `source='browser'`. The watcher keeps one site
span per registrable domain, so moving page-to-page on the same site is one
visit, exactly like the native Browse window. A private window, a paused or
disabled accessibility config, a blocked package and a redacted field all
produce no site row. The existing domain -> app map (section 7) then keeps the
mapped appointment running; no new mapping path is introduced here. The watcher
hashes its own source, the Linux reader and `VERSION` after each flush and
re-execs itself when one moves, so a pull or version bump is picked up without a
new login.

## 4. Measuring a live page

### POST `/manager/web/measure/live`

```
app, uuid?, url?, selector, index?, html, title?
```

- `html` is the live document (`document.documentElement.outerHTML`), capped at
  2 MB. Treat it as untrusted data; never evaluate it.
- Runs the existing `subs::web_measure_candidates($dom, $json, $selector, $index)`
  and returns the same shape as `/manager/web/measure/set`, plus
  `confirmation` HTML rendered from `web/web_measure_confirm`.
- The browser shows the candidates and, on Save, posts the existing
  `/manager/web/measure/submit` with the chosen `spec`.

## 5. Security invariants

- The browser WebView/WebKit view must not share the manager's cookie jar or
  data store, must not carry any `@JavascriptInterface`, and must not ignore TLS
  errors for external sites.
- A page loaded in Browse must not be able to reach the manager on localhost;
  block private-network navigation from the browser surface.
- The manager's own TLS handling (self-signed/wildcard) applies only to the
  app's own HTTP client, never to the browse view.
- Padlock/app-gate rules are unchanged. A native surface is admitted exactly as
  the app it belongs to.

## 6. Android home widget (implemented)

The launcher's **today** card reads `usage_sessions` directly from
`database/jawnos.db`. The app and Termux share a UID, and the manager's session
cookie is HttpOnly, so an HTTP request from the activity cannot see it. The card
is therefore offline and independent of the manager. It filters
`kind='site'` until the UsageStatsManager job lands.

## 7. Internet bookmarks and domain -> app

- `GET /manager/internet/sites` returns `{ sites, apps }`; each site is
  `{ domain, url, app, total_ms, last_at }`. `apps` is the picker's catalog
  (`{app,title}`): the house's built-ins and every appointment, so a site can
  belong to any app the house knows.
- `POST /manager/internet/site/app` with `domain`, `app` (empty clears) stores
  the mapping in settings `internet.domain_apps` (JSON, synced).
- In the page, the domain opens the native browser, the app opens
  `appointmentGrabber(app)`, and a type-in picker assigns the app. The picker
  offers every appointment the visibility rule shows here and now (the place's
  level and the running people set it; a hidden appointment stays out of the
  suggestions). The active tab is remembered in `localStorage.internet_tab`.
- A mapped domain is a session: while a native browser keeps posting site spans
  for it, the assigned app's appointment runs. The manager's slow loop
  (`subs::internet_site_appointment_tick`) starts it at the run's first span and,
  once no span has arrived for 60 seconds, stops it at the last span's end. A
  session the person started by hand is never stopped by this rule.
- Cookies persist in both browsers: Android's WebView cookie store (flushed on
  pause/stop) and the desktop browser's own `WebsiteDataManager` under
  `~/.local/share/jawnos/browser`.

## 8. Launcher apps and single-app view

- `GET /apps/list` is public (app names and icon paths only):
  `{ apps: [ { app, title, icon } ] }`, built from the system catalog plus apps
  with a `main_image` setting (not every record's app).
- A JawnOS app opens as a single window at
  `GET /manager/centre_view?app=<name>&timestamp=<ms>&source=ws` (app-gated;
  the WebView's session cookie is the credential). Fallback: the manager page.

## 9. Printer widgets

- `GET /manager/printer?kind=<clockface|timeline|leaderboard|calendar|narrator|continent>&w=<px>&h=<px>`
  (app-gated) renders a standalone page that draws the real printer on a canvas
  and sets `window.__jawnPrinterReady = 1` / `document.title = 'ready'`.
- The Android widget uses a headless WebView with the app's session, waits for
  ready, captures the WebView to a Bitmap and pushes it through RemoteViews.
  Update every 30 minutes; tap opens the manager.

## 10. Ad blocking in Browse

- **Baseline.** The window ships a curated list of ad-serving hosts (one
  declarative block rule each, third-party) and the containers those hosts
  leave behind (`css-display-none` rules). It is a starter, not an EasyList
  mirror; keep it to ad serving, not general analytics.
- **Bug mode.** The bug button at the end of the tab row arms a picker in the
  page. A tap hides the element under the pointer (preferring a nearby
  ad-named container) and posts its CSS selector to `jawnos_adblock`.
- **Storage.** The handler keys the selector on the view's own registrable
  domain, never on the message's `url`, and writes
  `~/.local/share/jawnos/browser/adblock.json` atomically. The list button
  beside the bug shows and removes what is blocked on the current site; the
  switch turns blocking off for every site.
- **CSP.** A strict `style-src` CSP rejects a later update to the document's
  sheet, so the person's selectors are also compiled into the declarative
  filter with `if-domain`. The sheet is the instant (optimistic) copy; the
  filter is the one that survives a strict site and reaches cross-origin
  frames.
- **Isolation.** The picker script runs in the isolated `jawnos_adblock`
  world, so a page cannot see or call it. The handler accepts messages only in
  browse mode and only while bug mode is armed.
- **Limit.** Blocking removes client-side ad requests and containers. It
  cannot remove ads stitched into a video stream by the server, and a player
  that refuses to start without its ad SDK may need blocking turned off.

## 11. Out of scope for this slice

- Android `UsageStatsManager` app-time (separate permission path).
- Enforcement/blocking of apps (an overlay or device-owner policy), as distinct
  from the ad blocking described in section 10.
- Replacing Android recents.
- Widevine/DRM on desktop.
- Syncing raw URLs across the mesh.

## 12. One Browse window: the control socket

Browse is one window per user. `desktop/jawnos_desktop/browser.py` binds a
user-only Unix socket at `$JAWNOS_BROWSE_SOCKET` (else
`$XDG_STATE_HOME/jawnos/browse-control.sock`, mode 0600) before the window is
built; the listening socket is the single-instance mutex. A second launch
(`jawnos-browse --url ...`, the Guide's `open_url` with
`browser: "jawnos-browse"`, or the Internet page) connects to it, sends one
JSON line and exits instead of starting a second profile owner.

- Requests are a closed vocabulary, validated in `control_parse_request` before
  any page is touched: `open`/`navigate` (`url`, `new_tab`), `search` (`query`,
  the browser's own DuckDuckGo search), `read`/`snapshot`, `click` (`target`),
  `hover` (`target`), `fill`/`type` (`target`, `text`), `select` (`target`,
  `text` = option label or value), `key` (`key`, optional `mods` = shift only),
  `scroll` (`direction`, `amount` 1..20), `back`, `forward`, `reload`, `focus`
  and `ping`. Actions may carry `expect` (`url_contains`, `title_contains`,
  `text_contains`). Unknown commands, missing fields, bad addresses, delete or
  backspace, ctrl/alt/meta keys and oversized lines answer
  `{ ok: false, error }`.
- `read` returns the current tab's `url`, `title`, `loading`, capped visible
  text (`SNAPSHOT_MAX_TEXT`, 8000 chars), `truncated` and `controls` (up to 60
  entries keyed `b1`, `b2` for links and buttons and `f1`, `f2` for fields, each
  with role, label and optional href/value/checked; a select also carries its
  options). The snapshot script assigns `data-jawnos-key` on the page's
  controls; password and hidden inputs are never listed and no password value
  is returned. `click`, `hover`, `fill`, `type`, `select`, `key`, `scroll`,
  `back`, `forward`, `reload`, `open` and `search` run one fixed action and
  return a fresh snapshot after the page settles. A target is a key from the
  last read or a label that matches exactly one control; an ambiguous or stale
  target is refused. A click on a destructive label (send, pay, buy, purchase,
  checkout, transfer, withdraw, donate, subscribe, delete, remove, wipe, format,
  shutdown, reboot, unlock, log out, sign out) is refused, and fill/type/select
  never write a password or file field. A key is sent as a real key event to
  the page view (Enter, Escape, Tab, Space, the arrows, Home, End, PageUp,
  PageDown, with optional shift); hover dispatches the hover events and moves
  the pointer to the control. `expect` adds `verified` and `verify_miss` to the
  snapshot. Nothing is stored or logged.
- The control socket is out-of-band, not a page bridge: no page can see or
  call it, the Browse view keeps its own profile and still has no app-key
  bridge, and `_navigate` still refuses private-network addresses unless
  `JAWNOS_BROWSE_ALLOW_PRIVATE=1`. The answer goes to the local client only
  and is never logged.
- `browser` `sitemap` takes the site domain and a title, reads robots.txt's
  `Sitemap:` lines and `/sitemap.xml` through `Web.pm` `web_sitemap_lookup`
  (public http(s) only, each redirect rechecked, bounded sitemaps/bytes/time;
  sitemap index followed, `<video:title>`/`<news:title>` or the URL slug used),
  and opens the single exact title or slug match in the browser. Season and
  episode qualifiers are left out of the title match (the answer keeps the
  person's query). When the request names a season/episode — explicit
  `season`/`episode` fields or the same words in the title — the opened page
  then chooses that episode in the same action: a season `<select>` is set
  first when the episode is not listed, then at most two scrolls of a long
  list, then the matching episode control is clicked; `play` then clicks the
  page's play control ("Watch now" first). A step that cannot be found notes
  so in the answer and leaves the opened page as the result. Without an exact match it names the closest matches and does
  not navigate. The lookup is a page finder for the Guide, not a crawler or a
  stored index; a successful answer is cached for 10 minutes (`cache` app
  `web`, context `sitemap_` plus a hash of the site and lowercased title) so a
  repeat skips the walk, while failures are not cached. A clear phrase such as
  "go to tubi and watch the red green show season 1 episode 4" plans
  `browser` `sitemap` in the JawnOS browser through
  `browser_sitemap_intent_plan` (`tubi` maps to `tubitv.com`; an explicit
  dotted domain also works), carrying `season`, `episode` and `play` from the
  person's words.
- `--mode measure` and `--check` never forward or bind: the measure picker
  and the offscreen check stay their own windows. A launch whose URL is not
  http(s) starts its own window and shows the address error as before.
- The Guide reaches the JawnOS browser through `open_url` with
  `browser: "jawnos-browse"`; `JawnOS::Platform::Shell::open_url_in` passes
  `--url`, and "open the JawnOS browser" resolves through
  `open_url_intent_plan`. It works the page with `act` `do: "browser"`
  (`read`, `click`, `hover`, `fill`, `type`, `select`, `key`, `scroll`,
  `back`, `forward`, `reload`, `search`, `open`, `sitemap`, `focus`, `tabs`,
  `switch_tab`, `new_tab`, `close_tab`, `wait_for`, `find`, `media`,
  `download`): `guide_device_browse` speaks the socket and
  `guide_device_browse_snapshot` builds a `BROWSER PAGE` prompt block on
  browser turns only, from the same read. A turn is a browser turn when the
  previous exchange worked the browser or the words are browsing words
  (`help::browser_transcript_asked` / `browser_question_asked`), so a spoken
  follow-up that drops the subject still carries the page and keeps the
  `browser` tool in the narrowed prompt. That block and the observation are
  volatile for the turn and never written to a row, a setting or a log; the
  browser's open and search actions start the launcher when no window is
  running.
- Tabs, waiting, find-in-page and media ride the same socket. Every snapshot
  also carries `tabs` (index, title, address, active) and `media` (kind, label,
  paused, muted, position and duration). `switch_tab`/`close_tab` resolve a
  listed number or a unique title/address fragment in the browser and refuse
  ambiguity; closing the last tab through the socket is refused (it would
  close the window, as the tab strip's own close does). `wait_for` polls
  snapshots server-side until its text/url/title/label conditions all hold or
  `timeout` (default 15s, capped 60s) passes, answering with `found` and
  `waited_ms` either way. `find` jumps with the browser's own find and reports
  the match count. `media` runs a fixed script on the first `<video>`/`<audio>`
  (play, pause, toggle, mute, unmute, fullscreen, exit fullscreen); with no
  media element it refuses and names that, rather than touching a control.
  `seek` takes a position in seconds or a percent through the media.
  `download` (by address, or by clicking the download control) arms the
  download handler for 30 seconds: the file saves to Downloads under its
  suggested or asked name with no save dialog for a voice request to answer,
  and a stale arm lapses so a later manual download still asks. The snapshot
  script walks shadow trees and same-origin frames (cross-origin frames are
  not readable from the page), lists in-viewport controls first among its
  60, appends same-origin frame text and media, installs a deep key finder
  (`window.__jawnosFindKey`) that the click/fill/select/hover scripts prefer
  (frame elements are clicked with their own `click()` rather than trusted
  coordinates, which would land wrong), and reports `focused` from the
  window itself so the Guide can tell which surface is in front.
- Surface routing: one turn, one surface. `guide_browser_turn` (help.pl)
  gates the browser snapshot and tool — explicit browser words win, then a
  focused browser window, then weak browsing signals only when no WebUI
  window is in front (attached page/controls, or a manager front app) — and
  a browser turn suppresses the WebUI page/controls prompt blocks.
  Deterministic plans (open a site, sitemap watch) are explicit utterances
  and bypass the gate by design; `open_url` to a system browser has no
  read-back and is read, if at all, through the focused-window `screen`
  tool. The `page` tool stays gated on an attached WebUI page payload, the
  mirror image of the browser gate.
