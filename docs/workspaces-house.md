# Workspaces across the house

**Status:** the house keeps the desktops and the places of their bars, and each desk carries the
roster of its windows and the machine that hosts it. A guest shows a hosted desk's windows as remote
tiles that open the host's Manager; the per-window live view is the next landing.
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

Reads assemble the rows: `subs::workspace_house_read`
(`lib/JawnOS/Domain/Misc.pm`) collects the `workspace_desk_*` rows for device `all`, skips
tombstones, merges the legacy document once, and sorts by each desk's `order`. The template embeds
its result as `house_workspace`, and `GET /manager/shell/workspace_house` returns it.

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

Each desk carries a `windows` array in the same house row. The array is semantic. It never stores
pixels, and no rectangle travels: every machine lays the same windows out for itself.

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
- `terminal_id` and `window_id` are the host's own instance ids for the multi-window apps (a
  Terminal session or a Folders window), the ids `window_storage` already keys on.
- `title` is what another machine shows on the tile until the live view is up.
- `visible` is `yes` or `no` - on screen, or minimised or put away on its desk.
- `size` is `normal` or `max` - the semantic placement, not a rectangle. The host turns it into
  pixels on its own screen.

The host builds the roster from the windows whose own desk is this one
(`jawnosWorkspaceRoster`, `public/js/manager/shell_workspaces.js`). The desk write is
`POST /manager/shell/workspace_desk` (`lib/JawnOS/Controller/manager_misc13.pm`, `action_45304`):
the server validates and clips the desk's fields, writes that desk's own row, and refuses a
removal that names a machine other than the desk's host. Taking a desk over sends `expected_host`;
if the stored host has changed, the reply is a conflict and the caller mirrors instead of claiming.
Reads use `GET /manager/shell/workspace_house` (`action_45303`). `GET /manager/shell/machines`
(`action_45302`) reports each peer's `signatorial` and `online` (including a LAN-reachable peer), so
a desk's `host` can be matched to the peer that runs it.

### Who owns the desk

A desk is hosted by one machine at a time. While that machine is online it owns the live windows,
writes the roster, and keeps the hidden desks running. The other machines do not open duplicate
local copies of a hosted desk: they read the roster and mirror it. Ownership converges rather than
being a strict lease: a takeover is a compare-and-set against the host the machine last read, and
when two machines both see a host go offline, the loser of the later sync yields on the next house
refresh (its local copies are closed and it mirrors the winner).

While the peer list has not loaded, a host is assumed present, so a desk is not stolen from a
machine that is simply slow to answer (`jawnosWorkspaceHostOnline`). A host no longer in the
machine roster has left, and the desk may be adopted.

A guest's bar shows the host desk's windows as remote tiles; the host machine's name rides in the
tile's title/hint, and the switcher panel's row carries it as a badge. Pressing one opens that
machine's Manager (`jawnosRemoteManagerOpen`, the same `/manager/remote_manager` ticket a peer desk
uses); it does not open a local copy of the app. This is the interim step - the per-window live
view is the next landing. A remote tile's right-click
carries no local window menu, because the window is not here to close or minimise
(`public/js/manager/windows.js`, `public/js/manager/taskbar_edit/01_window_events.js`).

Switching to a desk whose host is offline takes it over: this machine claims `host`, writes itself
as the host, and opens the roster's windows locally (`jawnosWorkspaceDeskAdopt`, then
`windowRetriever`). A machine that hosts a desk but lost its own browser session recovers the same
way from the roster (`jawnosWorkspaceHostResume`). The house row is the election: the last writer
is the host, and a returning machine that writes again has taken the desk back.

### A hidden desk keeps running

On its host, a desk that no machine is looking at is still a desk. Its windows stay open and
hidden, not destroyed, so switching to it does not rebuild them. The switcher hides the windows of
the desk being left and restores their own visible/minimised state when it returns
(`public/js/manager/shell_workspaces.js`, `jawnosWorkspaceWindowApplyOne`). While the host is
online, a guest mirrors that set from the roster and the host keeps the windows themselves alive.

## Next landing: the live per-window view

### One window, not the whole Manager

The peer plumbing is already here. `/manager/remote_manager` resolves a peer's own address and
mints the ticket that signs the window in, and `jawnosRemoteManagerOpen` opens it
(`public/js/manager/manager/11_lock_session.js:127`). A guest's remote tile already uses that path,
which is why a press opens the host's whole Manager. The next landing asks the host for one window
instead: the same ticket and sign-in, carrying the window's key rather than the whole Manager.

For live pixels, use the house's existing remote-desktop vocabulary rather than a new codec:
Motion JPEG frames as described in `docs/remote-desktop-protocol.md` §3, cropped to the host
window's rectangle, and the input events of §4 with their coordinates mapped into that rectangle.
The host composites and sends only the window's pixels; the guest never stores the host's rect in
the house row. The existing decoder and the `remote_input_apply` clamps stay the reference.

## Before the live view: one window per app

A desk that mirrors its host avoids a second local instance. Duplicating a window onto another
desk, or adopting a desk on the same machine, does not: two windows of the same app then exist at
once. Several apps are still page singletons:

- **Gallery** keeps module-level state in `var gallery` and addresses one `#gallery` element
  (`public/js/images.js:17`, `public/js/images.js:293`).
- **Music** keeps the player, stream and video state in module-level objects (`mao`, `musicStream`,
  `music_video`) and one `#music` surface (`public/js/music.js:1`, `:209`, `:226`).
- **The IDE and Editor** address `#ide` (`templates/ide.html.ep:135`) and `#editor`
  (`templates/editor.html.ep:1`); the Editor also keeps module-level block and drag state
  (`public/js/manager/editor.js:16`).

Marker is the pattern to copy: `markerInit` treats a different canvas as a brand-new window and
starts fresh (`public/js/manager/marker/02_input_panel.js:91`). Each app above needs the same
thing - state keyed to the window rather than the page - before a desk may hold two of its windows
or a window may move between machines.

## Limits today

- The house row carries each desk's semantic roster, not pixels. A guest's remote tile opens the
  host's whole Manager; there is no per-window view and no cropped picture yet.
- `active` is stripped from the house copy by design; there is no house-wide front desk.
- A host is elected by the last writer. A host that leaves the machine roster is treated as gone,
  and the next machine to switch to the desk claims it.
- Gallery, Music, the IDE and the Editor are singletons; only Marker resets per canvas, so a desk
  cannot yet hold two of their windows.
- The house does not peer-sync `websockets`, which carries `window_storage`
  (`docs/AGENTS-notes.md`), so a window's saved session state stays on its machine until the roster
  carries it.
- Floating bars are clamped to the screen. A roster window's size is semantic, and the host lays it
  out on its own screen.
- Remote desktop v1 still has live `?transport=tcp` and `turns:` validation outstanding; the
  per-window picture inherits that path (`docs/remote-desktop-protocol.md`).

## References

- `docs/remote-desktop-protocol.md` - the Motion JPEG picture, the input vocabulary, and the
  handshake the per-window view reuses.
- `docs/AGENTS-notes.md` - per-machine database identity and the settings/`websockets` sync rules.
