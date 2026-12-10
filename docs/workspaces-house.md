# Workspaces across the house

**Status:** the first landing is landed: the house keeps the desktops and the places of their
bars, and each machine fits them to its own screen. Per-desk window rosters and host hosting are
the next landing.
**Entry point:** `docs/roadmap.md`.

## The goal

A workspace is one desktop: its taskbars and docks, and the windows it was running. The house
keeps the desktops; each machine draws them at its own size and keeps its own choice of which one
is in front.

The windows belong to the machine that runs them. While that machine is online it hosts the
workspace, and the other machines see it window by window over the peer remote-desktop path. An
offline host does not take its windows with it silently: the desk can be adopted, and the windows
come back from the machine that holds them.

## What is landed

### One house row

Desks and their bar descriptors live in one `misc` setting, `workspace_house`, written with
`device = 'all'`. Every machine reads the same row: `misc_setting` cascades the machine's own row
(its signatorial), then the device class, then `all`
(`lib/JawnOS/Domain/Name.pm`, `sub misc_setting`). `POST /manager/configure/misc_setting` writes
the row it is posted, so a post naming `all` writes only the house row
(`lib/JawnOS/Controller/manager_configure.pm`, `action_9421`).

The local `shell_layout` setting remains. It is the machine's own offline copy of the desks and
bars, and it is the only source of the active desk. The layout is seeded into
`jawnos_bar_settings` at page build (`templates/layouts/manager.html.ep`) and saved through the
same misc route by `jawnosTaskbarSave` (`public/js/manager/taskbar_edit.js:333`).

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

A desk added on a machine records `host`, that machine's signatorial, and `host_name`, the name a
person reads. A desk seeded from an older layout or written by hand starts unclaimed (`host`
empty). In this landing the fields are labels: they say which machine authored the desk. The next
landing gives `host` the job described below.

## Next landing: windows on the desk that owns them

### The roster

Each desk gains a `windows` array in the same house row. The array is semantic. It never stores
pixels.

    windows: [
      {
        key: "gallery-3f9a",
        app: "gallery",
        terminal_id: "",
        window_id: "",
        title: "Holiday photos",
        visible: 1,
        size: "normal"
      }
    ]

- `key` is a stable identity for the window within the desk, so a guest can match a window across
  roster writes.
- `app` is the app name the house already uses.
- `terminal_id` and `window_id` are the host's own instance ids for the multi-window apps (a
  Terminal session or a Folders window), the ids `window_storage` already keys on.
- `title` is what another machine shows in its taskbar until the live view is up.
- `visible` says whether the window is on screen, or minimised or put away on its desk.
- `size` is the semantic placement the window opens with - normal, maximised, or one side - not a
  rectangle. The host turns it into pixels on its own screen.

### Who owns the desk

The desk's `host` owns and writes its roster while that machine is online. Liveness comes from
`GET /manager/shell/machines`, which already reports each peer's `online` state from the peer
roster (`lib/JawnOS/Controller/manager_misc13.pm`, `action_45302`). The local machine is online by
definition; a remote host is online when its row says so.

An offline host lets a guest adopt the desk. The guest writes itself as `host` and `host_name` and
writes the roster it can run, so the desk follows the machine that can actually show the windows.
The house row is the election: the last writer is the host, and a returning machine that writes
again has taken the desk back.

A guest does not open duplicate local copies of a hosted desk's windows. It mirrors the host. A
press on a window's tile asks the host for that window; it does not call the local app opener and
does not create a second instance of the app beside the one the host is running.

### A hidden desk keeps running

On its host, a desk that no machine is looking at is still a desk. Its windows stay open and
hidden, not destroyed, so switching to it does not rebuild them. The current switcher already
hides the windows of the desk being left and restores their own visible/minimised state when it
returns (`public/js/manager/shell_workspaces.js`, `jawnosWorkspaceWindowApplyOne`); the roster is
what lets another machine see that same set.

### One window, not the whole Manager

The peer plumbing is already here. `/manager/remote_manager` resolves a peer's own address and
mints the ticket that signs the window in, and `jawnosRemoteManagerOpen` opens it
(`public/js/manager/manager/11_lock_session.js:127`). A peer desk already uses that path
(`jawnosWorkspaceMachineDesk`). The per-window view reuses the same ticket and sign-in, then asks
the host for one window instead of the whole Manager.

For live pixels, use the house's existing remote-desktop vocabulary rather than a new codec:
Motion JPEG frames as described in `docs/remote-desktop-protocol.md` §3, cropped to the host
window's rectangle, and the input events of §4 with their coordinates mapped into that rectangle.
The host composites and sends only the window's pixels; the guest never stores the host's rect in
the house row. The existing decoder and the `remote_input_apply` clamps stay the reference.

## Before windows travel: one window per app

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

- The house row carries desks and bars, not windows. A workspace's windows are still the local
  machine's.
- `active` is stripped from the house copy by design; there is no house-wide front desk.
- `host` and `host_name` are labels. Nothing elects a host, writes a roster, or mirrors one yet.
- Gallery, Music, the IDE and the Editor are singletons; only Marker resets per canvas.
- `/manager/remote_manager` opens a whole Manager. There is no per-window view and no cropped
  picture.
- The house does not peer-sync `websockets`, which carries `window_storage`
  (`docs/AGENTS-notes.md`), so a window's saved session state stays on its machine until the roster
  carries it.
- Floating bars are clamped to the screen. Window rosters are not built, so their fit rule is the
  next landing's work.
- Remote desktop v1 still has live `?transport=tcp` and `turns:` validation outstanding; the
  per-window picture inherits that path (`docs/remote-desktop-protocol.md`).

## References

- `docs/remote-desktop-protocol.md` - the Motion JPEG picture, the input vocabulary, and the
  handshake the per-window view reuses.
- `docs/AGENTS-notes.md` - per-machine database identity and the settings/`websockets` sync rules.
