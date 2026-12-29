# Workspaces across the house

**Status:** the house keeps the desktops and the places of their bars; each desk carries the machine
that hosts it, and every machine writes its own roster of the windows it has on that desk. A desk may
hold its own copy of a single-window app, Gallery/IDE/Editor key their state per window, and a host
can beam one window live to another machine over `$gb::remote_ws`. Music still keeps one player per
page.
**Entry point:** `docs/roadmap.md`.

## The goal

A workspace is one desktop: its taskbars and docks, and the windows it was running. The house
keeps the desktops; each machine draws them at its own size and keeps its own choice of which one
is in front.

The windows belong to the machine that runs them. While that machine is online it hosts the
workspace: it owns the live windows and writes their roster, and the other machines see that roster
as the desk's windows, marked with the host's name. An offline host does not take its windows with
it silently: the desk can be adopted, and the windows come back from the roster on the machine that
takes it over.

## What is landed

### One house row

Each desk is one `misc` setting row of its own: `app = 'misc'`, `device = 'all'`,
`setting = 'workspace_desk_<id>'`, `value` the desk JSON. `misc` is a protected app and the row is
`device = 'all'`, so `setting_house_row_shared` treats it as house data and the peer merge keeps it
as one house row (`lib/JawnOS/Manager/Part17.pm`). Because each desk is its own row, the merge's
newest-wins is per desk: two machines writing different desks cannot erase each other. A removal is
a tombstone row (`{id, removed: 1}`), which also syncs; the read returns those ids so an open page
drops the desk too. The legacy single `workspace_house` row is read as a fallback on each read; a
per-desk row for the same id wins, and a tombstoned id is never re-added from it.

The AI custom OpenAI-compatible endpoint list (`mail/ai_custom_endpoints`) and each endpoint's
`custom_<name>_key` follow the same rule: `ai_house_setting` names them house-wide, so the peer
merge keeps their `all` row on `all` instead of folding it onto the receiving machine's device
class, where the reader would never ask it. A per-device legacy row is only a fallback read.

Each machine's roster for a desk is a house row of its own as well: one row per desk and machine,
written through `POST /manager/shell/workspace_roster`. The desk row carries the desk, its bars and
its host; a roster row carries only the windows that one machine has open on that desk. The two
never overwrite each other, so a layout write from one machine cannot erase another machine's
roster.

Reads assemble the rows: `subs::workspace_house_read`
(`lib/JawnOS/Domain/Misc.pm`) collects the `workspace_desk_*` rows for device `all`, skips
tombstones, merges the legacy document once, and sorts by each desk's `order`. It attaches every
machine's roster to its desk as `rosters: [ {signatorial, name, windows, updated}, ... ]`, sorted;
the desk's own `windows` stays the host's legacy roster. The template embeds its result as
`house_workspace`, and `GET /manager/shell/workspace_house` returns it.

The local `shell_layout` setting remains. It is the machine's own copy of the desks and bars and
the only source of the active desk. It is a fallback when the house read fails; the house wins when
it has desks. The layout is seeded into `jawnos_bar_settings` at page build
(`templates/layouts/manager.html.ep`) and saved through the misc route by `jawnosTaskbarSave`
(`public/js/manager/taskbar_edit.js`).

The house copy wins for the desks and the bars. The local copy supplies `active` and is what a
machine uses when the house row cannot be read. A machine that comes back after the house has
changed keeps its own front desk when that desk still exists, and falls back to the first desk
when it does not.

### The desk in front is local

`layout.active` is deliberately stripped from the house copy. Which desk is in front is a choice
about the screen in front of the person, not about the house: a phone that opened on Workspace 2
must not move the desktop off Workspace 1. Switching desks still writes the local `shell_layout`
and nothing house-wide.

### Fitted to the screen

Floating bar boxes are clamped to the receiving machine's viewport when the layout is applied.
A box authored on a large monitor lands inside a small laptop screen: the rendered box's width and
height are capped at that window's size, and its position is kept on screen rather than negative.
The stored descriptor is not rewritten, so the house copy keeps the coordinates the author wrote
and each screen fits them on the way in (`public/js/manager/shell_layout.js`, `jawnosShellPlace`).

### Each desk names its host

A desk carries `host`, that machine's signatorial, and `host_name`, the name a person reads. The
machine that claims the desk writes both; a desk added on a machine starts claimed by that machine,
and a desk seeded from an older layout or written by hand starts unclaimed (`host` empty), ready
for the first machine to open a window on it.

### The roster

Every machine keeps a roster of the windows it has open on each desk. A machine writes its own
roster whether or not it hosts the desk: the host's copy is the live one, but a guest's own work
on the same desk is real too, and must survive another machine's layout write. The roster is
semantic. It never stores pixels, and no rectangle travels: every machine lays the same windows
out for itself.

    windows: [
      {
        key: "terminal|term-7f2a",
        app: "terminal",
        terminal_id: "term-7f2a",
        window_id: "",
        title: "build.log",
        visible: "yes",
        size: "normal"
      }
    ]

- `key` is a stable identity for the window within the desk - the app and its own instance id - so a
  guest can match a window across roster writes.
- `app` is the app name the house already uses.
- `terminal_id` and `window_id` are the machine's own instance ids for the multi-window apps (a
  Terminal session or a Folders window), the ids `window_storage` already keys on.
- `title` is what another machine shows on the tile until the live view is up.
- `visible` is `yes` or `no` - on screen, or minimised or put away on its desk.
- `size` is `normal` or `max` - the semantic placement, not a rectangle. The machine turns it into
  pixels on its own screen.

- `section` is the app's current sub-screen when it reports one. Intelligence marks its active pill
  (`data-workspace-section`) and asks the roster to sync on a pill change, so a house-wide live view
  can tell which machines have a particular screen open - the claim board watches for `agents` on
  Intelligence and `claims` on the IDE, and the landing queue watches for `land` on the IDE (the
  Claims pane's Land subpill, which stamps `land` while it is in front and `claims` for its sibling
  subpills). The IDE stamps its current mode as `data-workspace-section` and syncs on every mode switch. A window
  marked `visible: no` is not in view. The claim board watcher and the landing queue watcher
  each run only on the designated coding box (the QA nightly / landing authority,
  `qa_nightly_device`): every other machine, a phone included, skips the watcher before the roster
  read and is served by the authority's signed push. On the coding box the claim board watcher
  skips its board read and relay while no machine shows the claim view, and the landing queue
  watcher runs only while the IDE Claims Land subpill is in view on some roster.

The machine builds each roster from the windows whose own desk is that one (`jawnosWorkspaceRoster`),
and `jawnosWorkspaceRosterPush` posts one roster per desk to
`POST /manager/shell/workspace_roster` with `desk`, `signatorial`, `host_name` and `windows`. The
payload is deduped per desk in `jawnosWorkspaceRosterSent`; the push never claims a desk and never
writes the desk's `windows`. The route also relays the write to the other active machines through
`remote_relay_request` (a relayed copy carries the signed peer and is never relayed again), so every
machine's house read carries the new roster and sub-screen at once; the relayed copy wakes the claim
board watcher on the machine that holds the checkout. A `remove=1` post (a machine leaving a desk, or the person forgetting it)
writes a tombstone in the same row - `{desk, signatorial, host_name, removed, updated}` - instead of
deleting it, so the removal syncs; `workspace_house_read` skips a roster whose `removed` is set, so it
pools no windows and cannot stand in for the desk host's legacy `windows`. A successful write or remove
broadcasts a bounded `workspace_roster` frame (`desk`, `signatorial`, `name`, `windows`, `removed`)
through `Websocket::send('server', ...)`, which walks both `$gb::ws` and `$gb::remote_ws`. The desk
itself is still written by
`POST /manager/shell/workspace_desk` (`lib/JawnOS/Controller/manager_misc13.pm`, `action_45304`):
the server validates and clips the desk's fields, writes that desk's own row, and refuses a removal
that names a machine other than the desk's host. `jawnosShellHouseSave` sends a copy of each desk
with `windows` and `rosters` removed, so a layout write cannot clobber either. A desk with no
`windows` key preserves the stored legacy roster. Taking a desk over sends `expected_host`; if the
stored host has changed, the reply is a conflict and the caller mirrors instead of claiming.
Reads use `GET /manager/shell/workspace_house` (`action_45303`). `GET /manager/shell/machines`
(`action_45302`) reports each peer's `signatorial` and `online` (including a LAN-reachable peer), so
a desk's `host` and each roster's machine can be matched to the peer that runs it.

### The health read and private windows

`GET /manager/shell/workspace_status` (`action_45306`) is the switcher's one combined read, so a
phone at high CPU is not shown as merely "online". `subs::workspace_status_read`
(`lib/JawnOS/Domain/Misc.pm`) returns `{ at, desks, machines, local, rooms }`:

- `desks` is the house read, each desk augmented with `host_online`, `host_machine` (the matching
  machine row) and `window_count` (the machine rosters' windows, or the desk's legacy `windows`
  when no roster exists, with a roster the house already copied into `windows` counted once).
  `windows` and `rosters` remain for the panel. A stale legacy list is never counted beside an
  empty roster set: the client desk summary follows the same rule.
- `machines` merges the levels snapshot by signatorial with the peer lister, carrying
  `usage` (cpu/cpu_scope/mem/cores), `battery` (percentage/status/pph/eta), `seen`, `stale` (seen
  older than five minutes), the peer's `uuid`/`manager` for Open Manager, and `load1`/`load_known`
  from a crew advert. A missing or zero load is unknown, not idle.
- `local` is this machine's own row, for its chip.
- `rooms` is the same newest-first room list `GET /manager/shell/rooms` returns.

The route sets the fast levels stamp (`subs::levels_fast_request`) so an open panel asks for a fresh
pass; the helper does not. The existing machines, rooms and house routes stay for older pages.

The roster is house-wide, so a private window is never written into it: `jawnosWorkspaceRoster`
skips a `.wind` with `data-private="yes"` or `data-private-mode="yes"`, any window while the body is
in `data-private-mode`/`data-private-place`, and a media app showing a non-empty generic `[unlock]`
fingerprint grant. That is the same rule the preview store applies. The roster entry carries the
generic `data-activity` value when the window has one, and the write route keeps it.


### A cached roster and a live push

A page keeps the last roster it saw from every machine in `localStorage` under
`jawnos_workspace_rosters`: one entry per signatorial,
`{ name, at, desks: { <desk id>: [windows] } }`. The embedded house seeds it at load and every house
refresh merges the fresh rosters into it, stamping `at`. The switcher's Remote windows pool reads the
cache straight away, so a page load shows a machine's windows before its row arrives.

A roster older than fifteen minutes is stale: its windows are left out of the desk counts and the Guide's open-window answers, while the Remote tab still shows the row marked stale. A live page re-states its unchanged roster every five minutes so it does not age out while a window is still open. A fresh roster always wins. A machine the fresh house no longer names is still shown from the cache,
marked **stale** when `Date.now() - at` is past `jawnosWorkspaceRosterTTL` (15 minutes) or **cached**
when it is younger; either way its row still renders and a press is a best effort. A stale cache asks
for one background `jawnosWorkspaceHouseRefresh`, at most once a minute, so a machine that has come
back is seen live.

The roster route broadcasts `{type:'workspace_roster', desk, signatorial, name, windows, removed}` on
the sender's socket when it accepts a roster. `wsMessageDispatch` hands it to
`window.jawnosWorkspaceRosterPushReceived`, which updates that machine's cache and the desk in memory
(deleting the entry when `removed`) and schedules one switcher-panel rebuild. A burst of pushes - a desk park/close-all fan-out, several machines re-stating, or the sender's own broadcast echo - is coalesced into a single rebuild on a short idle timer, and a closed panel rebuilds nothing, so every page still sees a roster change without waiting for its next house read or paying a rebuild per frame.

Each machine roster in the pool carries a small **Forget** action. It posts
`{desk, signatorial, host_name, windows: '[]', remove: 1}` to
`POST /manager/shell/workspace_roster`, drops that machine's cache entry for every desk, and rebuilds
the panel. It tombstones only that one desk's roster for that machine; the desk itself and every other
machine's roster are untouched.

### Who owns the desk

A desk is hosted by one machine at a time. While that machine is online it owns the live windows,
writes the host's roster, and keeps the hidden desks parked (saved and closed, reopened on
return). The other machines keep their own
local windows on the desk and write their own rosters too; every roster is listed in the switcher's
Remote windows pool, not painted on the local bar, so a machine's own work is never replaced by a
host that claimed the same desk.

Ownership converges rather than being a strict lease: a takeover is a compare-and-set against the
host the machine last read, and when two machines both see a host go offline, the loser of the later
sync yields on the next house refresh (its local copies are closed and it mirrors the winner).

While the peer list has not loaded, a host is assumed present, so a desk is not stolen from a
machine that is simply slow to answer (`jawnosWorkspaceHostOnline`). A host no longer in the
machine roster has left, and the desk may be adopted.

The local bar always shows the local windows. Another machine's hosted desk is a pool in the
workspace switcher's **Remote windows** section, grouped by desk: a header names the desk's host
and its online/offline state, and under it one sub-header per machine roster that has windows
names that machine and its state, with a row per window. Each row carries the window's own themed
icon and title, and pressing it opens the live share if that roster entry is beaming or that
machine's Manager otherwise (`jawnosRemoteManagerOpen`, the same `/manager/remote_manager` ticket a
peer desk uses). An offline machine is marked unavailable rather than offering a dead press, except a
cached row, which is a best-effort press; each machine roster also carries a **Forget** action (see
below).
Nothing appears on the local bar until the person presses **Mirror windows here** on that desk in
the pool, which opens the host's windows as guest copies on that desk only
(`jawnosWorkspaceDeskMirror`, `public/js/manager/shell_workspaces.js`), never as this machine's
own windows or roster. Switching to the desk does not mirror it on its own; **Stop mirroring**
closes the guest copies again (`jawnosWorkspaceDeskMirrorClose`).

### Release and Host here

The pool has per-desk actions. **Make this machine the host** sets `desk.host` to this
machine's signatorial and `host_name` to its name, then writes the desk; **Release this desk** clears
both. Either way `jawnosWorkspaceDeskRehost(ws, host, name)` writes only the desk - the copy it
sends carries neither `windows` nor `rosters` - and updates the desk in memory. Host here is shown
for a desk another machine hosts, online or offline. Release is shown wherever a desk has a host,
including when this machine is the host: that is how the desktop stops hosting the Table's desk and
lets the laptop claim it. **Mirror windows here** appears on a desk another machine hosts with
windows and opens them as guest copies here on that press only; **Stop mirroring** appears while
guest copies are open and closes them. A desk appears in the pool when another machine hosts it or
when another machine has written a roster for it, so a locally hosted desk another machine is
waiting for is still there to release.

Switching to a desk whose host is offline takes it over: this machine claims `host`, writes itself
as the host, and opens the roster's windows locally (`jawnosWorkspaceDeskAdopt`, then
`windowRetriever`). A machine that hosts a desk but lost its own browser session recovers the same
way from the roster (`jawnosWorkspaceHostResume`). The house row is the election: the last writer
is the host, and a returning machine that writes again has taken the desk back.

### A hidden desk is parked, not running

On its host, a desk that no machine is looking at is still a desk, but its windows do not stay
live: a hidden window's timers, polls and renders kept spending the machine (a phone at high CPU
for windows nobody could see). Switching away now parks the desk being left
(`jawnosWorkspaceParkAway`, called from `jawnosShellWorkspaceSet`): its roster is pushed, its
windows are saved and marked `parked` in their saved records, and they are closed. A local window
playing media stays live (the music desk is the point of a hidden desk), a guest copy always parks,
and a private window is left to its own lock. The saver keeps a parked
record (`windows/01_storage.js`, `jawnosWindowRecordLive` pruning), and entering the desk again
reopens exactly those records (`jawnosWorkspaceDeskRestoreStored`), so switching back restores the
desk as it was left without a hidden desk ever running unseen. A reload likewise restores only
the desk in front: parked records for other desks are skipped by the retriever until their desk
is entered.

Clearing the desk from the bird (`close_all`) closes every window through its own close path
(close button, app teardown, `window_closer`, media lock) and releases app teardown hooks whose
window was already gone, so a detached Music player stops its audio and Android keepalive. It then
writes this machine's empty rosters (`jawnosWorkspaceRosterClear`) and asks the server to clear the
tab's saved `websockets` window list in `POST /manager/close_all`, so the switcher, the Guide and the
next reload do not bring back the windows just closed.

### Each machine owns its first desk; a remote desk is in addition

The desk in front when a machine has not chosen one is its own (or unclaimed), never another
machine's hosted desk that sorts first in the house rows (`shell_layout.js`,
`jawnosShellLayout`). An explicit desk switch records `active_pick` in the local layout so a desk
the person chose stays in front; without it, an open page prefers a desk this machine hosts even
when the local copy still names the shared Main. Entering another machine's hosted desk does not
mirror its windows: the host's roster stays in the pool until **Mirror windows here** is pressed,
which opens guest copies (`jawnosWorkspaceDeskMirror`) on that desk only. Guest windows are marked
`data-ws-guest`, are never saved into this machine's window records or written into its roster,
keep their media paused, and park (closing) with the desk when it is left. Another machine
claiming a desk therefore never closes this machine's windows on it: every machine keeps its own
roster on every desk, and the house refresh no longer closes local copies when the host changes.

### A reload rebuilds from this machine's own rosters

The tab's saved windows are matched server-side by tab id and user agent
(`GET /manager/window_retriever`, `manager_misc4.pm` `action_13131`): an absent parameter no
longer becomes `= NULL` (which matched nothing), and the newest saved tab set wins. When the
server has no set for the tab - a new tab, a cleared session, a version change - the page rebuilds
this machine's windows from its own per-desk rosters (`jawnosWorkspaceOwnRosterWindows`,
`jawnosWorkspaceRosterStorage`, `jawnosWorkspaceOwnRosterRetriever`), the desk it was on being the
one in front. `jawnosWorkspaceHostResume` covers desks whose windows arrive after that restore.

## The live per-window view

A window's menu carries **Share live**. The press is the browser gesture `getDisplayMedia` needs;
the host captures only that window's rectangle, posts JPEG frames to
`/manager/window_share/frame`, and the server relays them through `$gb::remote_ws` to the guest page
that joined the share. The guest page (`/manager/window_share?share=...`) is served by the host and
connects with `remote=yes`; its pointer and key events go back to the host's own `$gb::ws` socket
and are mapped into the window. The protocol and limits are `docs/workspace-windows-live.md`; the
picture and input vocabulary are `docs/remote-desktop-protocol.md` sections 3-4.

The share's invite travels in that machine's roster (`share_url`), so a row in the switcher's Remote
windows pool opens the live picture while the machine is beaming, and the machine's Manager
otherwise. The guest never stores the machine's rectangle.

## The switcher

The Workspaces panel is the switcher. It has four tabs: **Desks**, **Remote**, **Saved** and
**Machines**. Desks lists each desk with a small semantic mini-map of what is open, its window and
minimised counts, and the host's CPU, RAM and battery when known; it marks the one in front. Remote
groups the windows other machines have open by desk and then by machine; each group is folded until
opened, names the machine's online, offline, stale or cached state, and shows its health and six
windows at a time. Saved lists the console's rooms with their window count and age. Machines lists
this machine and the peers with health, last-seen and Open Manager. A corner close button puts the
panel away, and Reload page at its foot reads the manager again.

Each desk in Remote carries Make this machine the host when another machine hosts it (or nobody
does), and Release this desk wherever it has a host. Each machine's group carries Forget, which drops
that machine's cache entry for every desk and tombstones its roster for the one on screen, leaving the
desk and every other machine's rows alone. The local bar always shows the local windows: another
machine's windows are never painted on it, and nothing in the pool touches the local desks until a row
is pressed or that desk is chosen, when its host's windows mirror there as guest copies.

## One window per app

The window layer includes the desk in a window's identity and saved record, and `windowMaker`
refreshes only a copy on the target desk - or appends a new one when the app is open on another
desk. A press opens another copy on the desk in front instead of walking to the desk that holds one.

The app state follows: Gallery, the IDE, the Editor and the coding chat key their view state to the
window element, so each desk's copy keeps its own files, tabs, scroll and panels. Music, Studio and
Office keep a session per window too (see `docs/workspace-per-window-apps.md`). Marker already
resets per canvas (`public/js/manager/marker/02_input_panel.js:91`).

## Limits today

- Per-window CPU is not available: a browser window is not a process, so there is no CPU figure to read
  for one. On Android the machine's CPU reading covers JawnOS only.
- A desk's picture is a semantic mini-map, not a live pixel thumbnail: a local desk uses its
  windows' own on-screen boxes, a remote desk uses its roster's themed icons and titles, and a live
  picture exists only while the host is beaming with Share live.
- The house row carries each desk's semantic roster and every machine's roster for it, not pixels. A
  row in the switcher's Remote windows pool opens the live picture only while that machine has
  pressed Share live; otherwise it opens the machine's Manager. The taskbar itself never paints
  another machine's windows.
- `active` is stripped from the house copy by design; there is no house-wide front desk.
- A host is elected by the last writer. A host that leaves the machine roster is treated as gone,
  and the next machine to switch to the desk claims it.
- Music's audio element, stream and remote session are still one per page, so two Music windows
  share the player; its view state is per window. Gallery, the IDE and the Editor are per window.
- The house does not peer-sync `websockets`, which carries `window_storage`
  (`docs/AGENTS-notes.md`), so a window's saved session state stays on its machine until the roster
  carries it.
- Floating bars are clamped to the screen. A roster window's size is semantic, and the host lays it
  out on its own screen.
- Full Remote desktop's WebRTC data-channel transport still has live `?transport=tcp` and `turns:`
  validation outstanding against the switch's coturn and a symmetric NAT agent
  (`docs/remote-desktop-protocol.md`, section 10.1). The per-window **Share live** view uses a separate
  ordinary-websocket + HTTP relay (`/manager/window_share/*`, `$gb::remote_ws`;
  `docs/workspace-windows-live.md`): it reuses the Motion JPEG picture and input vocabulary but not
  the WebRTC transport, so the tcp/turns validation is not a Share-live dependency today.

## References

- `docs/remote-desktop-protocol.md` - the Motion JPEG picture, the input vocabulary, and the
  handshake the per-window view reuses.
- `docs/AGENTS-notes.md` - per-machine database identity and the settings/`websockets` sync rules.
