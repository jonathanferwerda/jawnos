# One window per app, across the house

**Status:** the window layer lets one desk hold its own copy of an app (the desk is part of the
window's identity, save key and restore key). Gallery, the IDE, the Editor and the coding chat are
done; Music now has a per-window player too: each Music window owns its media element, queue,
position and decoded clocks, while the one remote/LiveKit stream, the engine-primary video overlay
and the server caches follow the window in front. This file tracks the rest.

## Instance policy: one copy per workspace by default

State isolation (the tables below) makes multiple windows *possible*. It does not decide when a
second window is *wanted*. The recommended house rule is one window per app per workspace: pressing
the app's start-menu row raises and refreshes the copy already on the desk. A second copy is only for
apps whose window owns an independent piece of work.

### Multi-instance

| App | Why | Existing key |
| --- | --- | --- |
| Terminal | one session per window | `data-terminal-id` |
| Folders | one folder tree per window; explicit New Window | `data-window-id` |
| Office | one document and editing session per window | `officeWindows` |
| Chat | one conversation per window | `mailWindows` |
| Email | one account/folder view per window | `mailWindows` |
| Editor, IDE | one document/project per window | `editorStates` / `ideStates` |
| Browser | sites side by side | `internetWindows` |
| Notes, Tasks, People | records side by side | `notesWindows` / `taskWindows` / `peopleWindows` |

### Multi on request

Gallery, Relational, Budget, Travel, Measures, Market, Store and Warehouse keep per-window state, so
a second copy is safe. Default to the open copy; offer **New window** for the case that needs two
views. `JAWNOS_WINDOW_MULTI_ON_REQUEST` names this group; `jawnosWindowNewWindowAllowed` accepts an
app in either map, so the Multi-instance apps get the row too.

The row lives in the shared window menu (`jawnosWindowContextBuild`, mounted under
`jawnosWindowMenuBuild`), so the title bar's icon and right-click, the taskbar's window button,
the dock's open-window face, the start menu's right-click and the desk app menu all offer it. It calls `jawnosWindowNewWindow(app, timestamp)`, which
opens the app with `{ new_window: true }`.

### One per workspace

Everything else. In particular:

- **Music, Pen, Mailbox** — one player, one conversation, one mail umbrella.
- **Marker** — one canvas.
- **Studio, Stage, Synth** — one engine/device; a second window is a view of one session, not a second
  instrument.
- **Phone, Clock** — one live call and one clock; the world ring already covers time zones.
- **Weather, Health, Power, Sound, Display, Network, Security, Packages, Controllers, Process Monitor,
  Embedded, Notifications, Configure, Help, Handbook, Intelligence, Box Office, Library, Camera, Scan,
  Video, Remote Control** — a status or control panel, one reading.
- **Cards, Twirl, Minesweeper, Pipedream** — one play session per game.
- **Citizen, Resident, Guest, Blacklisted** — one person-type page.
- **Calendar** is a shared canvas printer, not a window app. **Search, Console, Keyboard and
  Calculator** are overlays, not windows.

### Enforcement

The policy is enforced in `windowMaker`, not in each app's opener. When a render names no target
window, a singleton app adopts the live window of that app on the desk — the active desk when the
render names none — so the start-menu press raises and refreshes the open copy instead of appending a
second one.

`JAWNOS_WINDOW_MULTI` is the allowlist: the apps in the Multi-instance table above append. Terminal
and Folders keep their instance ids (`data-terminal-id`, `data-window-id`) through every render, so
they stay multi and bypass the singleton fallback; Folders now also forwards `new_window`, so the
press mints a fresh `data-window-id` instead of reusing the open folder tree.

`JAWNOS_WINDOW_MULTI_ON_REQUEST` is the second allowlist: those apps reuse the open copy by default
but may be asked for another. The generic opener path carries `options.new_window` into
`windowMaker` (and `appWindowOpenerNow` forwards an opener's `v.new_window` through
`centreViewWriter`), which suppresses the fallback for that render. A bespoke opener that mints its
own stamp cannot carry the option, so `jawnosWindowNewWindowRequest` queues one intent per app in
`windowTiledNewWindowApp`: only the New Window press sets it, it expires after 15 seconds, and that
app's next render consumes it.

A window's own menu is the full window menu, so the taskbar's window button and the dock's
open-window face now open `jawnosWindowMenuBuild` (with Close, Maximize, Minimize, **New window**,
Move, Show on desktops and **Always on top**) instead of the reduced taskbar or dock menu. The start
menu's right-click on an open app does the same, with the dock's add/remove row above it, and a desk
app shortcut adds a New window row when its app is open. A closed app pin or face keeps its
add/remove menu.

Restore, live-update and in-window gestures name their target before that fallback runs
(v0.1.5358): a restore adopts its shell or stamp, an update adopts the window it is redrawing, and a
setting change or navigation inside a window adopts the window the gesture came from. The singleton
fallback therefore covers only a start-menu press that names no window.

## The recipe

Every app is converted the same way; a change is one app (or a small sibling group) at a time.

1. **Resolve the window.** Every entry point takes (or finds) the `.wind` element: an element, a
   jQuery object, the window id `window_<timestamp>`, or the opener's `timestamp`. A
   `window_<timestamp>` id is unique for the page's life.
2. **Key the state.** Move module-level state for that app into a map keyed by the `.wind` id
   (`galleryWindows`, `ideStates`, `editorStates`, `musicWindows`). The first window may adopt the
   old globals so a single window behaves exactly as before.
3. **Scope the DOM.** Replace `document.getElementById('app')` and `$('#app')` with a lookup inside
   the window (`$win.find('.app_root')`), adding a scoping class in the template if the id is not
   enough. Two windows may carry the same inner id; the scoped query is what keeps them apart.
4. **Leave the shared truth shared.** Server records, a person's settings, a global unlock grant and
   one audio/network connection stay page-wide; say so in a comment. The goal is independent
   *windows/views*, not two edits to one record.
5. **Preserve the restore.** A window restored from a saved record is opened by
   `appWindowOpenerNow` with its desk and timestamp; the opener must pass that through so the app
   resolves the right window. A bespoke opener that mints its own window id is fine as long as it
   uses the stamp it was handed.
6. **Test it.** `perl scripts/tests_for.pl <files> --run`; the app's existing tests must stay green.
   Add an assertion that the app keys state by the window and scopes its lookups.

### Office: one editing session per window

Office keeps its whole editing session — the open document, surface, active
sheet/slide, mounts, editor instance and dirty/save state — in
`officeWindows[win id]`. The names the surface parts already used
(`officeSheetEdit`, `officeWriterEdit`, `officeSlidesEdit`, `officePdf`,
`officeSelected`, ...) are accessors into the current window's slot, so binding a
window (a capture listener binds before any handler runs) switches the session
without flushing or closing the other one. Closing a window releases only its
slot (timers, grid frame, PDF document, menu); the window layer still owns the
DOM.

Stored document bytes, the vendor libraries and the save/export routes stay
shared. Two windows may open the same record: each save writes its own uuid, and
a window adopts the head version another Office window on this page just saved,
so the later save is the head (last save wins). A same-instant pair can still
surface the store's conflict revision, and a save from another device is still
version-checked and reported as a conflict.

## Done

| App | Key | Notes |
| --- | --- | --- |
| Terminal, Folders, Now | own instance id | several windows already |
| Marker | canvas | resets when the canvas changes |
| Gallery | `galleryWindows[win id]` | `public/js/images.js`: the salon-style photo wall keeps a per-window resize observer (or a MutationObserver geometry fallback under jawn-web), a thumbnail-ratio relayout timer and the day/week/month time headings (light days gather into a week, a light week into a month); the headings use getter-only Date arithmetic and manual month/day names when a host lacks Date setters or toLocaleDateString |
| IDE, Editor, coding chat | `ideStates` / `editorStates` | agent chat rail kept trunk (singleton) |
| Music | `musicWindows[win id]` + per-window player | `public/js/music.js`: each window's `tree`, `<video>` element, position, queue and decoded clocks live in its slot; `musicPick` scopes lookups; one remote/LiveKit stream, the MSE engine and the server player/content caches follow the front window; the icons view's salon-wall row model and place map live on the window state |
| Market, Store, Warehouse | `marketWindows` / `storeStates` / `warehouseWindows` | browse/view per window; list, stock, cart and customer shared |
| People, Notes, Tasks | `peopleWindows` / `notesWindows` / `taskWindows` | selected person/note/task, filter, scroll and open panels per window; server records and one task list setting stay shared |
| Phone, Clock | `phoneWindows` / `clockWindows` | pane, dial draft, list scroll and open IVR panels per Phone window; face and unfolded alarm per Clock window. One live call, one ring, the time-machine moment, and the server records stay shared. Calendar and the clockface are shared canvas printers, not window apps |
| Power, Travel, Measures | `powerWindows` / `travelWindows` / `measuresWindows` | poll clock, sleep draft and map/overlay view per window; the machine reading, plans, map settings, maps and measures stay shared |
| Studio, Stage | `studioWindows` / `stageWindows` | channel/take selection, transport display, Media sheet and scroll per window (Studio); pill, editors, mixer scene/mutes/scroll and Remote emitter/device/search per window (Stage); Studio also keeps a **song, mixer, take list, transport and channel/pedal graphs per window** in the shared AudioContext, while the device, output bus and sample/library catalogs stay shared and only the front window's transport runs (one engine, serialised). Stage's scene/device records, sound plan and IR catalogue stay shared |
| Mailbox, Email, Chat, Pen | `mailWindows[win id]` | selected conversation/folder, search, sort, list/rail scroll and open panels per window; the account, the one mail socket, the message/contact records and a send stay shared |
| Camera, Scan, Browser, Office | `cameraWindows` / `scanWindows` / `internetWindows` / `officeWindows` | unclaimed selection and file target (Camera), ticked pages, target, poll clock and status (Scan), tab, address draft and pane scroll (Browser), selected document, surface tab, files panel and status (Office) per window. The stream and sensor reading, the scan pool and scanner rules, the saved pages/site usage stay shared. Office's editing session — the open document, surface, active sheet/slide, mounts, editor instance and dirty/save state — is keyed to its window; the stored document bytes, vendor libraries and save/export routes stay shared, and two windows may hold the same record (the last accepted save is the head) |
| Twirl, Minesweeper, Pipedream | `twirlWindows` / `minesweeperWindows` / `pipedreamWindows` | board/grid/level, score view, cursor and scroll per window; each game keeps one play session (a second window is another view of that one game) |
| Synth | `synthWindows[win id]` | chosen preset, computer-keyboard octave and piano-roll scroll per window; the patch (and its server record), the one engine/audio context, the sequencer/arp and the MIDI device stay shared |
| Display | `displayWindows[win id]` | selected device tab, chosen remote machine, scroll and open wallpaper groups per window; the per-device settings, wallpaper catalogs and machine list stay shared server truth |
| Relational | `relationalWindows[win id]` | chosen construct/type, search, open details panel and the two scrolls per window; the construct graph and its links stay shared server records |

## Inventory (start menu order)

`terminal folders clock calendar notes tasks weather health budget market measures travel mailbox email chat pen store warehouse people gallery music ide editor marker studio stage sound power network security intelligence help handbook embedded configure notifications console keyboard calculator camera scan browser office packages controllers relational cards twirl minesweeper pipedream synth display phone remote_control`

Status: `done`, `batch 1`, `batch 2`, `batch 3`, `todo`, or `stateless` (a window with almost no
client state, so nothing to key).

| App | Files (JS / template) | Status |
| --- | --- | --- |
| weather | `manager/weather*.js`, `apps/weather*` | done |
| power | `manager/power.js`, `apps/power*` | done (`powerWindows[win id]`; reading and plans shared) |
| sound | `manager/sound.js`, `apps/sound*` | done |
| network | `manager/network.js`, `apps/network*` | done |
| health | `manager/health*.js`, `apps/health*` | done |
| budget | `manager/budget*.js`, `apps/budget*` | done |
| travel | `travel.js`, `apps/travel*` | done (`travelWindows[win id]`; person's map settings and map records shared) |
| measures | `manager/measures.js` | done (`measuresWindows[win id]`; measure records shared) |
| market | `manager/market.js`, `apps/market*` | done (`marketWindows[win id]`; list and receipts shared) |
| store | `store.js`, `store/*.js`, `apps/store*` | done (`storeStates[win id]`; `page` on `/store`; cart and customer shared) |
| warehouse | `manager/warehouse.js` | done (`warehouseWindows[win id]`; stock and settings shared) |
| people | `manager/people*.js` | done |
| notes | `manager/notes.js` | done |
| tasks | `manager/tasks.js` | done |
| mailbox/email/chat/pen | `mail*.js` | done (`mailWindows[win id]`; account, socket, records and send shared) |
| phone | `manager/phone.js` | done (`phoneWindows[win id]`; live call, gateway status and server records shared) |
| clock/calendar | `manager/clock*.js`, `manager/calendarprinter.js` | done (`clockWindows[win id]`; server alarms/timers, one ring and the time-machine moment shared); calendar and clockface are shared canvas printers |
| studio/stage | `manager/studio.js`, `stage*.js` | done (`studioWindows` / `stageWindows`; each Studio window owns its song, mixer, transport and channel/pedal graphs on the one shared device/output, and the front window's transport is the live one; Stage records and patch shared) |
| cards | `manager/12_cards.js`, `apps/cards*` | done (`cardsWindows[win id]`; board and view per window, draws, one play session and the banks shared) |
| twirl/minesweeper/pipedream | games | done (`twirlWindows` / `minesweeperWindows` / `pipedreamWindows`; board and view per window, one play session per game) |
| camera/scan/browser/office | capture/embed | done (`cameraWindows` / `scanWindows` / `internetWindows` / `officeWindows`; stream, scan pool and saved pages stay shared; each Office window owns its full editing session — document, surface, editor instance and dirty state — while stored bytes and save/export routes stay shared) |
| synth | `manager/synth.js`, `synth_presets.js`, `synth/*.js`, `apps/synth*` | done (`synthWindows[win id]`; preset/octave/scroll per window, patch, engine, audio context, seq/arp and MIDI shared) |
| display | `manager/display*.js`, `apps/display*` | done (`displayWindows[win id]`; per-device settings, catalogs and machine list shared) |
| relational | `manager/relational.js`, `relational/workspace.html.ep` | done (`relationalWindows[win id]`; construct graph and links shared) |
| terminal/folders/marker/gallery/ide/editor/music | | done |
| security/help/handbook/embedded/configure/notifications/console/keyboard/calculator/packages/controllers/intelligence | | verified one-shot: the visible choice is shared server/localStorage/window-store state, or page-local by design (controllers); keyboard/calculator are one page-wide overlay, console is a native bridge, handbook is server-rendered, and help already resolves the active Help window |

## Batching

Three disjoint batches run in parallel per landing, one subagent per batch, then the scoped picker
and the landing queue. A batch owns its app JS and templates only; it never edits `windows.js`,
`shell_workspaces.js` or another app's files. After each landing, flip the status in this table.
