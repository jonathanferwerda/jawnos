# One window per app, across the house

**Status:** the window layer already lets one desk hold its own copy of an app (the desk is part of
the window's identity, save key and restore key). The remaining work is per-app: each app's state
must be keyed to its window, not the page. Gallery, the IDE, the Editor and the coding chat are done;
Music has per-window view state but one player. This file tracks the rest.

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

## Done

| App | Key | Notes |
| --- | --- | --- |
| Terminal, Folders, Now | own instance id | several windows already |
| Marker | canvas | resets when the canvas changes |
| Gallery | `galleryWindows[win id]` | `public/js/images.js` |
| IDE, Editor, coding chat | `ideStates` / `editorStates` | agent chat rail kept trunk (singleton) |
| Music | `musicWindows` | view/scroll only; one player |
| Market, Store, Warehouse | `marketWindows` / `storeStates` / `warehouseWindows` | browse/view per window; list, stock, cart and customer shared |
| People, Notes, Tasks | `peopleWindows` / `notesWindows` / `taskWindows` | selected person/note/task, filter, scroll and open panels per window; server records and one task list setting stay shared |
| Phone, Clock | `phoneWindows` / `clockWindows` | pane, dial draft, list scroll and open IVR panels per Phone window; face and unfolded alarm per Clock window. One live call, one ring, the time-machine moment, and the server records stay shared. Calendar and the clockface are shared canvas printers, not window apps |
| Power, Travel, Measures | `powerWindows` / `travelWindows` / `measuresWindows` | poll clock, sleep draft and map/overlay view per window; the machine reading, plans, map settings, maps and measures stay shared |
| Studio, Stage | `studioWindows` / `stageWindows` | channel/take selection, transport display, Media sheet and scroll per window (Studio); pill, editors, mixer scene/mutes/scroll and Remote emitter/device/search per window (Stage); one Studio engine/mixer/song/transport, and Stage's scene/device records, sound plan and IR catalogue stay shared |
| Mailbox, Email, Chat, Pen | `mailWindows[win id]` | selected conversation/folder, search, sort, list/rail scroll and open panels per window; the account, the one mail socket, the message/contact records and a send stay shared |
| Camera, Scan, Browser, Office | `cameraWindows` / `scanWindows` / `internetWindows` / `officeWindows` | unclaimed selection and file target (Camera), ticked pages, target, poll clock and status (Scan), tab, address draft and pane scroll (Browser), selected document, surface tab, files panel and status (Office) per window. The stream and sensor reading, the scan pool and scanner rules, the saved pages/site usage and an Office editor session with its stored bytes and save routes stay shared |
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
| studio/stage | `manager/studio.js`, `stage*.js` | done (`studioWindows` / `stageWindows`; one Studio engine/mixer/song/transport, Stage records and patch shared) |
| cards | `manager/12_cards.js`, `apps/cards*` | done (`cardsWindows[win id]`; board and view per window, draws, one play session and the banks shared) |
| twirl/minesweeper/pipedream | games | done (`twirlWindows` / `minesweeperWindows` / `pipedreamWindows`; board and view per window, one play session per game) |
| camera/scan/browser/office | capture/embed | done (`cameraWindows` / `scanWindows` / `internetWindows` / `officeWindows`; stream, scan pool, saved pages and an Office editor session stay shared) |
| synth | `manager/synth.js`, `synth_presets.js`, `synth/*.js`, `apps/synth*` | done (`synthWindows[win id]`; preset/octave/scroll per window, patch, engine, audio context, seq/arp and MIDI shared) |
| display | `manager/display*.js`, `apps/display*` | done (`displayWindows[win id]`; per-device settings, catalogs and machine list shared) |
| relational | `manager/relational.js`, `relational/workspace.html.ep` | done (`relationalWindows[win id]`; construct graph and links shared) |
| terminal/folders/marker/gallery/ide/editor/music | | done |
| security/help/handbook/embedded/configure/notifications/console/keyboard/calculator/packages/controllers/intelligence | | verified one-shot: the visible choice is shared server/localStorage/window-store state, or page-local by design (controllers); keyboard/calculator are one page-wide overlay, console is a native bridge, handbook is server-rendered, and help already resolves the active Help window |

## Batching

Three disjoint batches run in parallel per landing, one subagent per batch, then the scoped picker
and the landing queue. A batch owns its app JS and templates only; it never edits `windows.js`,
`shell_workspaces.js` or another app's files. After each landing, flip the status in this table.
