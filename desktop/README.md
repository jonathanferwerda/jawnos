# JawnOS for Linux (and the desktop)

This is the desktop port of the JawnOS Android app: the same jobs, on a normal
Linux desktop.

1. **A supervisor** — start, stop and restart the jawn Perl tree, open its UI or
   its log, and report whether it is up. This mirrors the phone's dashboard.
2. **A Bluetooth LE bridge** — the Linux twin of the Android `JawnBleService`.
   It is a real BLE *central* (BlueZ over D-Bus) that links to the watch or a
   board and relays the same JSON the rest of jawn already speaks. The wire
   protocol is identical, so `scripts/jawn-bt` and jawn's own Perl listener work
   against it with no changes.
3. **A wake-word listener** (opt-in) — the desktop half of the watch's voice
   path: the same microWakeWord gate, whisper on the utterance after it, and the
   Guide's answer spoken with the house voice. See "Wake word" below.

It runs on any distribution: the only requirements are `python3`, BlueZ, and —
for the GUI — PySide6 with **Qt WebEngine** (Chromium: the manager view, the
separate **Browse** window, and the session bar), or the opt-in **WebKitGTK**
manager view. The own **Jawnternet** engine (technical name `jawn-web`,
job 649) is the default when its staged
`perl/web/jawn-web` host is built (`perl scripts/build_web.pl`): the launcher
prefers it, then falls back to Qt WebEngine (the full WebRTC stack) or
WebKitGTK (RTC probed at runtime — Debian's build has no `RTCPeerConnection`,
so calls there open a Qt sidecar window). It declares no native RTC transport
yet, so calls open the same Qt sidecar. A saved `qt`/`webkit` choice or
`--engine qt` rolls the flip back. Chat's SMS emoji want a colour emoji font (Noto Color
Emoji). Everything is per-user; nothing needs root.

## Layout

```
desktop/
  jawnosctl              the command line (start/stop/status/log/ble/…)
  jawnos-desktop         the desktop window (Jawnternet default when staged, Qt/WebKitGTK fallback)
  jawnos-qt              the Qt WebEngine view directly
  jawnos-browse          the native Browse window (Qt WebEngine)
  jawnos-bt-daemon       the BLE bridge daemon (127.0.0.1:45999)
  jawnos-voice-daemon    the wake-word listener (off until `jawnosctl voice enable`)
  jawnos_desktop/        the Python package behind the three tools
    core.py              the portable supervisor (ports, start/stop, settings)
    engine.py            engine registry: availability + capabilities
    bridge.py            the toolkit-neutral page bridge (app key, scripts)
    gtk_shell.py         the WebKitGTK view (opt-in engine)
    gtk_panel.py         the GTK control panel + view for that engine
    ble.py               the BlueZ BLE bridge
    voice.py             the wake-word listener: mic -> gate -> Guide -> Piper
    cli.py               jawnosctl
    qt_shell.py          the JawnOS view (Qt WebEngine / Chromium)
    browser.py           the Browse window (Qt WebEngine, own profile)
    shell.py             the session bar (Qt)
    secrets.py           encrypted storage for the login ticket
  wakeword/              the native gate: the watch's model + front-end for the host
  systemd/               optional systemd --user units
  udev/                  the all-input rule for the desk
  jawnos.desktop.in      the application-menu entry
  icons/jawnos.png       the launcher icon
  install.sh             per-user installer
  install-wallet.sh      Sparrow + hardware-wallet USB rules (opt-in)
```

## Install

```sh
./desktop/install.sh                 # app + CLI + dashboard under ~/.local
./desktop/install.sh --autostart     # also bring the BLE bridge and app/site time up at login
./desktop/install.sh --systemd       # also install systemd --user units
./desktop/install.sh --input-access  # also let the desk read all keyboards/mice
./desktop/install.sh --with-wallet   # also install Sparrow + USB wallet rules
```

The installer copies the tree to `~/.local/share/jawnos/desktop`, links the
three tools into `~/.local/bin`, installs the icon and the menu entry, and
optionally sets up autostart or `systemd --user` units. `--input-access` also
installs `/etc/udev/rules.d/99-jawnos-input.rules` for the installing user's
group, so the desk can read every keyboard, mouse, touchpad and tablet (X11 and
Wayland alike) and write `/dev/uinput`. It needs sudo once; replacing a mouse
or keyboard needs no rerun because the rule matches the standard `ID_INPUT`
tags. You do not have to install it at all — the commands live at the tree
root and run in place from the checkout (their implementation and installer
stay in `desktop/`):

```sh
./jawnosctl status
./jawnos-desktop
./jawnos-bt-daemon
```

`./jawn` is the service entry those commands (and both apps) start; it is not
normally typed. The installed copy links the same three commands into
`~/.local/bin`.

Distro packages, when you need them:

| Distro | base |
|---|---|
| Arch / Manjaro | `python` `python-gobject` `python-dbus` `bluez` `bluez-utils` |
| Debian / Ubuntu | `python3` `python3-gi` `python3-dbus` `bluez` |
| Fedora | `python3` `python3-gobject` `python3-dbus` `bluez` |

The legacy desktop view is **Qt WebEngine** (Chromium): it is the default
fallback when the own jawn-web host is not staged. Install it first:

| Distro | Qt view |
|---|---|
| Arch / Manjaro | `pyside6` `qt6-webengine` `qt6-wayland` |
| Debian / Ubuntu | `python3-pyside6.qtwebenginewidgets` |
| Fedora | `python3-pyside6` `qt6-qtwebengine` `qt6-qtwayland` |

`qt6-wayland` is the Qt Wayland platform plugin; a Sway session has no X server
to fall back to. PySide6 with Qt WebEngine is required for the Qt engine:
`jawnos-desktop --engine qt` exits with an error and the package hint when it
cannot import it. The opt-in second engine is **WebKitGTK** (`python-gobject` +
`webkit2gtk-4.1` on Arch, `python3-gi` + `gir1.2-webkit2-4.1` +
`gir1.2-gtk-3.0` on Debian); pick it in either control panel's Settings card
("View engine") or with `--engine webkit`. `--engine auto` (the default when
no engine is saved) resolves the A11.3 flip: jawn-web when its staged host
answers `--capabilities`, else Qt, else WebKitGTK, so a machine with only one
of the two legacy engines installed still opens. Saving `engine` = `qt` or
`webkit` (or `--engine qt`) rolls the flip back. `JAWNOS_JAWN_WEB` names an
explicit staged host and wins: an absent path leaves jawn-web unavailable
instead of falling back to another checkout's host. The jawn-web adapter sends
every page socket URL (`ws_url`, `mail_ws_url`, `paperboy_url`) through its
local `/__jawn_ws/` tunnel; the Manager websocket script keeps its uuid dedup
ring, neighbour beat and stop timers sound (`t/2262-websocket-js-bugs.t`).

`install.sh` checks for the Qt view and prints the right command for your
distro if it is missing.

Chat relays SMS through the phone, so its emoji are part of the conversation.
If the system has no colour emoji font, every emoji draws as a blank box:

| Distro | emoji font |
|---|---|
| Arch / Manjaro | `noto-fonts-emoji` |
| Debian / Ubuntu | `fonts-noto-color-emoji` |
| Fedora | `google-noto-emoji-color-fonts` |

`install.sh` checks for it too, and `perl scripts/jawnos_deps.pl --desktop
--install` installs it with the other desktop extras (the first run of `./jawn`
does that automatically when a display is present).

Every system also needs the **VA-API driver for its GPU** (below), or video
decodes in software.

## Wake word ("Hey Jawn")

The desktop can listen for the same wake phrase the watch does. It is off until
you turn it on, and it runs as a normal user service:

```sh
./jawnosctl voice build          # compile the gate once (needs jawnos-fw + g++)
./jawnosctl voice test           # 4 seconds of mic; say "Hey Jawn"
./jawnosctl voice enable         # turn it on; it starts with jawnos-desktop
./jawnosctl voice status
./jawnosctl voice log -f
./jawnosctl voice disable
```

`voice build` looks for the firmware checkout at `~/jawnos-fw` (or
`JAWNOS_FW=/path/to/jawnos-fw`).

The listener is part of the desktop app session. When `voice.json` says it is
enabled, `jawnos-desktop` starts it after writing its session marker and stops
it on every way out, so quitting the app releases the microphone. The daemon
watches the same marker: if the app crashes, the listener sees a dead pid and
stops itself. The systemd unit is not enabled at login; `jawnosctl voice enable`
on a machine with no app is still a standalone run.

What happens on a wake: the gate fires, the listener records until the room
falls quiet, sends the clip to the manager's whisper route, strips the phrase,
asks the Guide in the Help thread, and speaks the answer with the house Piper
voice. It keeps the microphone open for a follow-up for a few seconds (the same
`Converse` behaviour), until "bye jawn" or the quiet window ends it.

Say "stop the wake word" to keep listening without the phrase (the any-speech
mode), and "start the wake word" or "resume the wake word" to require it again;
"stop listening" turns the listener off.

**The gate is the watch's model, not a second one.** `desktop/wakeword/` compiles
the `hey_jawn` (or `vad`/`jawn_do`) model from `jw/*_model.h` with the same
`micro_features` front-end the firmware uses, so the phrase and the cutoff are
the ones already trained. `jawn_do` is still the same model bytes as `hey_jawn`
(see `docs/voice-wake-words.md`), so only "Hey Jawn" fires today.

Settings live in `~/.config/jawnos/voice.json` (mode, cutoff, microphone source,
voice, follow-up). For a non-default mic, set `input` to a `pactl list short
sources` name (or an ALSA device) — `jawnosctl voice enable --input NAME` writes
it; the daemon uses `parec`, `pw-record` or `arecord`, whichever is installed.

The Sound app's **Voice** pill carries the same dropdowns — Off, Hey Jawn, Jawn
Do or Any speech, and System default, a named source, or **The engine's input** —
with Apply, Start/Stop, a four-second Test, **Turn the sound down while
listening** and **Ignore sound playing on this machine** (both on by default).
The engine option follows the patchbay's bound input node (`plan.inputs` in
`jawnos-audio` status), so the wake gate listens to the microphone the engine
already captures and follows it when the plan changes. The taskbar's Sound panel
has a compact wake row, and the speaker glyph carries a small green dot while
the gate is listening.

While the listener is on, the draggable **Jawn** on the desktop wears a yellow
listening ring, and a persistent system notification says what it is doing. The
ring turns light blue the instant the wake phrase starts a recording, green once
he understands the words, and red for a few seconds when he heard nothing or hit
an error; the native floating Jawn watches the state file and shows the change
immediately instead of waiting for its next poll. When he hears something his
speech bubble carries the transcript, then the answer;
the menu's Stop listening row stops the listener without
saying "bye jawn". The speech bubble carries every status line and hides itself
after ten seconds without a hover, press or keystroke. The default output is turned down
(10% by default) for the few seconds the question is recorded, then restored
before the reply is spoken, so a film or a song is not transcribed back into the
microphone. A durable volume marker and a startup recovery put the volume back
even if the daemon is restarted mid-capture.

**Machine audio is filtered out of the gate.** With **Ignore sound playing on
this machine** on, the daemon first asks PipeWire/PulseAudio for its WebRTC
echo-cancel module (mobile mode, which keeps the cost near 6% of a core instead
of full AEC3's ~47% after a playback stream has passed through it): it loads a
private canceller, moves the playback streams on
this machine's default sink into the canceller's virtual sink (the module
forwards them to the real sink, so nothing goes silent), captures the cancelled
source instead of the raw microphone, and moves the streams back and unloads
the module when the listener stops or the route changes. While it is active the
microphone's own capture volume is held at 30% (and put back on stop), because
a microphone clipping on a loud speaker cannot be cancelled; a small level gate
keeps the canceller's quiet residue out of the wake gate while near-end speech
still passes. That cancels a show, film or song from the speakers at any volume
while keeping the person's voice, and it covers a new playback stream within a
few seconds. A marker file lets the
next start restore the routing if the daemon crashes (the module keeps
forwarding audio meanwhile). If the sound server has no echo-cancel module, the
daemon falls back to reading the monitor source and comparing short-time level
envelopes with the microphone every 100 ms: machine-only frames are fed to the
wake gate and pre-roll as silence, while the person speaking over it passes
through. The fallback is a few thousand arithmetic ops a tick in pure Python,
with no FFT and no extra model.

When the audio engine owns the machine and its plan has a local `voice` source,
the listener follows the engine's published `jawn_voice_aec.monitor`: the engine
subtracts its own output block from the microphone with its pure-Rust echo
canceller and publishes the cleaned voice on a private null sink
(`engine/src/aec.rs`, `engine/src/voice.rs`), and the listener runs a WebRTC
residual stage over that source using the default sink as reference. An empty
setting (system default) follows that node too, since an ALSA duplex plan hides
the card's PipeWire capture node. It holds the engine's microphone source at 30%
while it listens and restores the source on stop; on an ALSA card it lowers the
card's `Capture` control by 10.5 dB instead. An engine restart or backend change
unloads and recreates the private sink; PipeWire moves the open capture stream to
the default source instead of ending it, so the listener checks the stream's real
source every few seconds and reopens the expected node.

The spoken turn goes to the same `voice_brain` the watch and Pen page use, so it
can act — play/pause, appointments, notes — and ask its own confirmation, not
only answer in prose.

### Floating Jawn on XFCE

`desktop/jawnos-voice-widget` is the native floating Jawn for an X11 desktop
(XFCE first). It is a frameless, always-on-top, sticky GTK window: the same
`persona/face` Jawn, a yellow listening ring with a small listening dot, and a speech bubble for what he
heard and the answer. Drag him anywhere; the position is remembered in
`~/.config/jawnos/voice-widget.json`. A tap toggles the bubble (a second tap
puts it away); its cross settles an unsolicited line on every surface. The
bubble puts every word under the face rather than above it, and hides itself
after ten seconds without a hover, press or keystroke. When a video goes
fullscreen he steps off the glass completely and returns when it leaves
fullscreen.

The desktop app owns him: `jawnos-desktop` starts the widget with its own pid
and stops it on every way out (the window, the tray's **Quit**, or **Quit and
stop jawn**). The widget watches that pid too, so a crash takes him with it. A
widget started by hand, or by the `jawnos-voice-widget.service` unit, is not
tied to an app session and keeps its old behaviour; the installer no longer
enables the unit at login, because the app is the normal owner.

**Quit the floating Jawn** in his menu closes him and the page companion
takes the indicator back over; **Stop listening** stops the listener itself
(the daemon keeps running until then).

The right-click menu is the same one the page companion shows: the manager
serves the rows (`/manager/sound/wake/menu`), and both surfaces render them and
map each row to their own action: an **Activity** submenu (Active, Calm, Idle), a **Size** submenu (the Guide pill's Small to Humungous; this widget redraws his face at the chosen size on its next poll, like the page), the Jawn surface
(**WebUI Jawn**, **Desktop overlay** or **Adaptive**), **Set as number 1 position**, **Chat**, **Change
outfit**, **Start/Stop listening**, **Open WebUI**, **Open Desktop** and **Quit
the floating Jawn** are therefore present on both, instead of each surface
carrying half the menu. The surface rows hand the character between the in-page
companion and the native overlay; **Adaptive** keeps the page's Jawn while its
window is in front and lets this overlay take the glass the moment it is not,
so one Jawn is always there; the overlay comes back where it was left, not in
the middle of the glass, and it reports that spot to the manager on every drop,
pin and avoidance step, so the page companion takes the same place back on the
next focus: a drag on either half is the spot the other keeps; the Open rows
launch the UI itself. **Chat**
opens the Guide chat on this machine only, and a quick fling of Jawn opens or
closes it; the frame is aimed at the machine that flung him, not every page in the
house. A fling is a gesture, not a move: he stays where the throw began. The bubble reflows beside the face on whichever side fits the row margins, and the whole window is clamped on the glass, so showing or growing a bubble never pushes his face off the edge.

While this process is running its pid file makes the manager hide the in-page
companion on that machine, so there is one Jawn on the glass; a phone or tablet
without the widget keeps the page companion. The OS notification card is no
longer used — the floating Jawn is the indicator.

The floating Jawn also steps aside. The open manager page reports its in-app
windows, its hard controls and its soft text/picture boxes, and the companion's
ranked spots to `/manager/sound/wake/layout`; a poll of that layout tells the
native widget when it covers the Music player or another page window or control.
On the desktop surface it also watches the OS directly on a background thread:
X11 top-level windows (geometry, frame extents, hidden state and the active
window, read through libX11) or Sway containers, plus visible accessible
buttons and text boxes through AT-SPI2 when python3-gi/Atspi is installed,
else through the existing `accessibility_linux.pl --obstacles` gdbus helper
(geometry and role only, never names or text). A window moved under him wakes
the avoidance pass immediately over the OS snapshot. It then tries the person's
spot first, then the ranked usual spots in order (the number 2 and number 3
positions), and finally the nearest clear cell. A drag records a new usual spot,
so the next move is back to a place the person chose; a manual drop holds while
clear and steps off when a window or clickable control covers it (the ranking
brings him back once it clears, and a tickle clears the pin). Text and pictures are the soft tier: a spot only
soft-covered is still a valid fallback, and he steps off text or a picture only
when a fully clear usual spot or cell exists, so a full-screen page background
or text box never sends him hunting from corner to corner when the layout
heartbeat refreshes. The page's own controls count only while that page window
is focused, so a background manager page does not pretend to be in front of
another application. Clickable surfaces include browser tab strips and their
close buttons, tab/tool bars, sortable headers, switches, combo boxes and any
accessible element that exposes an action (icons and custom-drawn controls
included); the AT-SPI reader walks each window branch breadth-first with a fair
share of the node budget, so a huge web document cannot starve the toolbar
where the back button lives. JawnOS Browse and the desktop shell force Qt's
AT-SPI bridge on so their controls are visible to the companion. A rapid
back-and-forth over the face fills a tickle meter; at the top he moves off
that spot at once and shuns it for a few minutes, treating the gesture as a
hint that says not here.

The spot follows the face between the two halves of adaptive. A drop, a pin or
an avoidance step posts the face's screen position to
`/manager/sound/wake/spot`, tagged with whether it was a manual drop and a
millisecond stamp; the manager keeps the newest stamp so a late request cannot
roll a drop back. The page reads it as `widget_spot` on the wake reading and
adopts it before showing the face back, while its own layout report carries the
page spot, its kind and stamp. The layout also carries the exact viewport origin
measured from a live pointer event (the outer-window chrome estimate is only the
fallback), so an embedded WebUI's own shell bars do not offset the conversion;
the widget echoes an adopted page spot back on the same stamp. A drag on either
half is the spot the other keeps, and an avoidance step never becomes the
person's pin. On the desktop the GTK widget takes that spot before it maps a
re-shown window: a withdrawn notification window is placed anew by the window
manager when mapped, and showing it first let that default (often the screen
centre) flash for a frame before the idle and 150 ms restores moved him, which
an enabled relocate or glide transition then played from. The pre-map move sets
the layer-shell margins or the requested geometry while the window is still
hidden; the post-show idle and late restores stay as the fallback for a window
manager that re-places after the map.

Every move the floating Jawn makes is logged with its cause, both endpoints,
the surface and the obstacle counts that drove it. The GTK widget writes to
`~/.local/state/jawnos/voice-widget.log` (`thejawn reason=...`); the Android
overlay and the in-page WebUI companion log the same lines to their browser
console and keep the last 200 on `window.thejawnOverlayLogLines` /
`window.thejawnCompanionLogLines`. Layout-change lines (`thejawn layout ...`,
`layout changed [...]`) show which report field woke the avoidance pass, which
is the quickest way to explain a face that moves while the desk looks still.
Layout freshness is the page's 30 s heartbeat plus slack
(`placement.LAYOUT_FRESH_SECONDS`), and the Idle layout poll stays inside that
window, so a focused but still page never reads as stale and makes adaptive
flash both Jawns. Every layout report also refreshes a separate heartbeat file
(`voice-widget-layout.beat`) without rewriting the watched layout file; the
widget reads it through the layout GET and its directory watch, and both the
widget and the wake listener's `ui_focused()` use that same freshness window.
The page beacons a `focused:false` report on `pagehide`, so a closed or
crashed page hands the glass back instead of leaving a surface believing a
stale `focused:true` layout is still live.

A voice turn shares the typed Guide's abilities: the deterministic intent chain,
the general `data` read, definitions, gestures and app actions run through
`voice_brain` with only the device's Voice controls as the ceiling. An action
that needs the browser (opening or closing a window, playing media, a page press
or a reading) is sent to the screen's console; a panel action the spoken brain
still cannot claim is refused with "I can do that in the Guide window, but not by
voice yet" rather than run blind.

While the listener is enabled the microphone is held open (that is what an
always-on gate is), so the desktop's own microphone indicator stays lit; `voice
disable` releases it and stops the service.

## Hardware wallet (Sparrow)

`./desktop/install.sh --with-wallet` installs **Sparrow Wallet** and the USB
rules a Ledger or Trezor needs. It is opt-in because a headless box has no GUI
wallet. The same work can be re-run alone:

```sh
./desktop/install-wallet.sh             # Sparrow + Ledger/Trezor rules
./desktop/install-wallet.sh --rules-only
./desktop/install-wallet.sh --dry-run
```

Arch/Manjaro uses the AUR (`sparrow-wallet`, `ledger-udev`); Debian/Ubuntu and
Fedora fetch the release package from GitHub and check its SHA-256 against the
published manifest; other systems get the official tarball under
`~/.local/opt/sparrow`. Every path is non-fatal: if it cannot install (no AUR
helper, no sudo), it prints the exact commands.

The wallet's key never leaves the device. JawnOS needs only the **account
xpub**:

1. Unlock the device and open its Bitcoin app.
2. Sparrow: **File -> New Wallet -> Single Signature -> Native Segwit (BIP84) ->
   Connected Hardware Wallet -> Scan -> Create Wallet**.
3. **Settings -> Wallet -> Show xpub**; copy the `zpub...`.
4. In JawnOS: **Configure -> App -> Account xpub**; paste it. Compare the "next
   invoice address" it reports with Sparrow's **Receive** tab.
5. Send a small test payment before relying on it.

The same hardware wallet can be used on **several Sparrows** (and several
machines): the key is on the device, and each Sparrow is an independent
watch-only view of the same account. Export the same account xpub, use the same
script type (`m/84'/0'/0'`), and close one app before opening the other (only
one process can hold the USB connection). Never "restore" the seed into a
computer; import the xpub instead. If two separate JawnOS houses share one
xpub, they will allocate the same address indexes independently - use one
house, or a different account per house, to avoid address reuse.

## The app's login ticket

The embedded view signs in with a ticket URL, stored encrypted under
`~/.config/jawnos/`: `jawnosctl ticket import <url>` stores one, `jawnosctl
ticket show` prints a masked copy, `jawnosctl ticket clear` forgets it.

On a machine that holds the house, `install.sh` mints the app its own ticket
once (`perl scripts/app_ticket.pl desktop`) and imports it. That ticket carries
the "forever" warranty, so it never expires and the manager opens without a
login. It is idempotent: an already-stored ticket is never overwritten, and
`JAWNOS_NO_TICKET=1 ./desktop/install.sh` skips the step. The ticket's row sits
in the box office beside the others and can be suspended or deleted there.

If the session lapses while the window is open, the view hands over to the
stored ticket again and signs itself back in, the same way a relaunch would: a
refused ticket leaves the Gate in view and stops retrying.

On a phone or tablet the same script with `--save` writes the URL to
`.shots/ticket.txt`, which is where the Android app's Open UI button looks for
it (and the fallback this view reads too): `perl scripts/app_ticket.pl phone
--save`.

## Headless server

A server wants the same supervisor with no screen. `install.sh --headless`
installs the `jawnosctl` CLI and a **system** systemd unit — no dashboard, no BLE
bridge, no menu entry, no login ticket:

```sh
./desktop/install.sh --headless
sudo install -m 0644 /tmp/jawnos-server.service /etc/systemd/system/jawnos.service
sudo systemctl daemon-reload && sudo systemctl enable --now jawnos.service
```

(Run the installer as root and it does those two lines itself.) Stop any jawn
already running by hand first — a `tmux` pane, say — so two masters do not fight
for the ports.

The unit runs `perl ./jawn` as the tree's owner, brings the master back if it
exits, and keeps the pty output in `~/.local/state/jawnos/jawn-stdout.log` (the
same file the desktop `--user` unit writes, so the error watch still tails it).
Control it with the same CLI:

```sh
jawnosctl status          # is jawn up? what version, and for how long?
jawnosctl log -n 200 -f   # tail the app's log
sudo systemctl restart jawnos
```

`status` reads the app's own `/manager/health` over loopback (no login needed
from the machine itself), so it reports the running version, uptime and peer
count, not merely that a port is open. The same data is a JSON read at
`/manager/health` and a plain page at `/manager/health/page`.

No GUI packages are needed — no PySide6 or PyGObject; `python3` alone runs the
CLI. The unit itself needs no Python at all.

## Using it

```sh
jawnosctl status              # is jawn up? is the BLE bridge up?
jawnosctl start               # start jawn (and the bridge, if tied)
jawnosctl stop                # take the whole tree down
jawnosctl restart             # restart jawn
jawnosctl watch               # restart when the running version is not the disk version
jawnosctl open                # open the JawnOS app (a browser on a headless box)
jawnosctl log -n 200 -f       # tail ~/manager.log
jawnosctl dir ~/jawnos        # point at a different jawn tree
jawnosctl autostart enable    # start the BLE bridge and app/site time at login
```

`jawnos-desktop` is the same thing as a window, with a live status line, the
folder setting, and the autostart / "BLE bridge with jawn" checkboxes. On its
first run the window opens at two-thirds of the screen, in the screen's own
orientation (a wide monitor gets a wide window); after that it reopens where it
was left — same size and position, or maximized, or fullscreen if that is how
you left it. (Position is remembered on X11; Wayland lets the compositor place
windows, so only the size and the fullscreen/maximized state carry over there.)

`watch` keeps a host on the code that is actually on disk: every minute it
compares the running version (`/manager/health`) with `VERSION`, and restarts
the tree when they differ — a code sync (git or a peer tar) replaces the files
without touching the process, which is how a server could sit on old code while
its `VERSION` already said the new one. The dashboard runs the same check on its
own tick and also applies a newer `desktop/` tree and restarts itself, so a
pushed desktop change lands without pressing **Update app**. That automatic
restart follows a change in the desktop tree's **content**, not a manager
`VERSION` bump: a version bump alone no longer restarts the app, and touching a
file without changing it does not either. **Update app** still applies any edit
under `desktop/` on demand. The desktop page always takes its scripts through
the press-to-update pill, so a hidden page cannot reload itself and take focus
from another window.

Add `--tray` for a status-tray icon: it carries jawn's state as a coloured dot
in the corner of the icon — green running, amber starting/restarting, red
stopped. Left-click opens the window, right-click shows the menu, and **Quit and
stop jawn** takes the jawn tree (and the bridge) down before the app exits, so
quitting from the tray leaves no process behind. The plain **Quit** item closes
only this dashboard process and leaves jawn (and the bridge) running.
On Wayland the tray dot and its menu are self-hosted layer-shell surfaces
(`jawnos-tray`, anchored top-right under the bar) rather than a StatusNotifier,
AppIndicator or `QSystemTrayIcon` host menu; the legacy tray paths remain for X11.

The jawn directory is found automatically (the checkout this lives in, else
`~/jawnos`); override it with `jawnosctl dir`, the `JAWNOS_DIR` environment
variable, or the folder box in the dashboard.

### How it maps to the phone

| Android | Linux |
|---|---|
| `JawnLauncher.startJawn` | `jawnosctl start` — `perl ./jawn`, detached |
| `JawnLauncher.stopJawn` | `jawnosctl stop` — `manager_killer.pl master` |
| `JawnDashboardActivity` | `jawnos-desktop` |
| `JawnLogActivity` | `jawnosctl log` / the dashboard's log window |
| `JawnDot` overlay | `jawnos-desktop --tray` |
| `JawnBootReceiver` | XDG autostart / `systemd --user` |
| `JawnBleService` (GATT central over Android Bluetooth) | `jawnos-bt-daemon` (GATT central over BlueZ D-Bus) |

## The BLE bridge

The daemon listens on **127.0.0.1:45999** and speaks newline-delimited JSON —
exactly what the Android daemon speaks, so the shared `scripts/jawn-bt` client
works unchanged:

```sh
jawnosctl ble start           # the root command; the same as ./desktop/jawnosctl
./scripts/jawn-bt status
./scripts/jawn-bt scan 8      # lists nearby LE devices
./scripts/jawn-bt connect 64:E8:33:4B:38:39 \
    --service 6e400001-b5a3-f393-e0a9-e50e24dcca9e \
    --rx      6e400002-b5a3-f393-e0a9-e50e24dcca9e \
    --tx      6e400003-b5a3-f393-e0a9-e50e24dcca9e --mtu 512
./scripts/jawn-bt send '{"type":"hello"}'
jawnosctl ble stop
```

The daemon starts no links on its own by default: jawn's manager asks for the
radios this machine may serve (the homebase rule), which is what stops two
machines racing for one peripheral. Once a link is asked for, the daemon
reconnects it with backoff if it drops - the same hands-free behaviour as the
phone. A daemon run without jawn (for testing) keeps the old startup restore
with `jawnos-bt-daemon --restore`.

A code pull that moves the bridge's own files (`ble.py`, its launcher, the
install, or the modules it imports) restarts a running daemon after
`install.sh` has copied the new tree. A bridge that was stopped stays stopped;
a systemd-owned bridge is restarted through `jawnos-bt.service`.

Two implementation notes carried over from Android, because they matter:

* **Framing.** A payload that does not fit one write is split as `<i>/<n>:` plus
  a chunk and reassembled by the watch (`jw.ino::ble_frame_ingest`). The chunk
  size is derived from `--mtu` exactly as the Android daemon derives it.
* **Never block the loop.** The Android worker that one bug froze in a 25-second
  connect could not answer `shutdown`. Here all Bluetooth work runs on the GLib
  main loop and the D-Bus connect is asynchronous, so a slow or absent device
  never stalls the daemon.

jawn's own Perl bridge is allowed to answer watches from a machine that is not
the `mobile` hub as long as the daemon is actually reachable on loopback
(`subroutines.pl::ble_bridge_capable`). That is what lets a desktop with the
bridge running reply to a `room_request` or push a toggle; on the phone the
behaviour is unchanged.

## Media and video

Qt WebEngine decodes media through **Chromium's** own media stack (FFmpeg +
VA-API), so video quality follows Chromium and the GPU driver; the WebKitGTK
engine decodes through GStreamer instead. Hardware decode needs the VA-API driver for
your GPU (the table below); without one, video decodes on the CPU and the rest
of the view still uses the card.

The Music overlay's bounds audit is `~/.local/state/jawnos/mse.log`
(`jawnos-mse:` lines with the file, stream, buffered span, queue bytes and
reset/drop counts).

`~/.config/jawnos/webkit.env` is the WebKitGTK shell's escape hatch again
(its `WEBKIT_*` renderer switches apply in that engine), and the Qt shell
still reads its non-`WEBKIT_*` keys (`JAWNOS_GPU`, `LIBVA_DRIVER_NAME`).

### GPU on the Qt view

The Qt shell keeps the card in the render path. Before the `QApplication`
exists it sets

```sh
LIBVA_DRIVER_NAME=<the card's driver>
QTWEBENGINE_CHROMIUM_FLAGS=... --ignore-gpu-blocklist --enable-gpu-rasterization
```

The VA-API driver follows the DRM vendor in
`/sys/class/drm/card*/device/vendor`, and is named only when a
`/dev/dri/renderD*` node exists and the matching `*_drv_video.so` is installed:

| Card | Vendor ID | `LIBVA_DRIVER_NAME` | Installed by |
| --- | --- | --- | --- |
| Intel Gen9+ | `0x8086` | `iHD` | `intel-media-driver` |
| Intel older | `0x8086` | `i965` (fallback) | `libva-intel-driver` |
| AMD | `0x1002` | `radeonsi` | Mesa's VA-API driver |
| NVIDIA | `0x10de` | `nvidia` | `libva-nvidia-driver`, or VA-API from the proprietary driver |
| virtio, bochs, VMware, VirtualBox, qxl | `0x1af4`, `0x1234`, `0x15ad`, `0x80ee`, `0x1b36` | _(unset)_ | virtual GPUs have no VA-API |
| NVIDIA via nouveau | `0x10de` | _(unset)_ | nouveau has no VA-API |

A value you already exported (or put in `webkit.env`/`qt.env`) always wins: the
shell never overrides `LIBVA_DRIVER_NAME`. NVIDIA needs the proprietary driver
or `libva-nvidia-driver` for hardware decode; without one, video decodes on the
CPU and the rest of the view still uses the card.

With a render node and a real card, the two Chromium flags keep a blocklisted
GPU off SwiftShader and the raster work on the card, which is what stays smooth
when the machine is busy. A machine with **no render node**, with **only a
virtual display GPU**, or with **only a weak integrated Intel GPU** (the
pre-Ice Lake HD/UHD generations Chromium blocklists, Skylake HD 530 included —
forcing those onto the GPU path runs them out of GL memory under the video
engine's textures), gets the software path instead
(`--disable-gpu --disable-gpu-compositing --use-gl=angle --use-angle=swiftshader
--enable-unsafe-swiftshader`), so Chromium does not spin a failing GPU process
(the live image under QEMU otherwise logs ZINK/Vulkan and DRM errors); the page
still renders, and ANGLE's SwiftShader still gives WebGL pages a software context
so features such as the camera-gesture recognizer work. Discrete AMD/NVIDIA cards and
modern integrated Intel (Iris/Iris Xe and newer) keep the GPU path, so a
machine with a real GPU still opens on it, and in a hybrid machine the
discrete card wins the choice. `JAWNOS_GPU=1` forces the GPU flags even on a
virtual card or a weak integrated Intel, `JAWNOS_GPU=0` asks for software,
`JAWNOS_GPU=auto` (the unset default) is this hardware choice, and an
existing `--disable-gpu` in the flags is never touched.

`--probe` reports the WebGL renderer, so this is checkable rather than
assumed: on a GPU-path machine it names the card, on a software-path one it
names the software rasteriser instead:

```sh
./desktop/jawnos-qt --probe
# ... "gpu":"Mesa Intel(R) HD Graphics 530 (SKL GT2) / Mesa Intel(R) HD Graphics 530 (SKL GT2)"
```

`~/.config/jawnos/qt.env` is the Qt escape hatch (`KEY=VALUE` per line, `#`
comments; the real environment always wins). `JAWNOS_GPU=0` there asks for the
software path (`--disable-gpu --disable-gpu-compositing --use-gl=angle
--use-angle=swiftshader --enable-unsafe-swiftshader`), and any extra Chromium flag
can be added with `QTWEBENGINE_CHROMIUM_FLAGS=...`. `webkit.env`'s
non-`WEBKIT_*` keys are honoured too, so `JAWNOS_GPU` and `LIBVA_DRIVER_NAME`
still work there; its `WEBKIT_*` switches mean nothing to Chromium and are
skipped.

### Scrolling on the Qt view

Qt leaves Chromium's scroll animator off by default, which reads as scrolling
in steps. The shell turns it on (`ScrollAnimatorEnabled`) in the Qt profile
before the first page exists, so the Manager and every peer Manager window
opened from it glide between positions and Browse does the same on its own
views. This is the Qt counterpart of the removed WebKitGTK view's
`enable-smooth-scrolling`.

The animator smooths the deltas it is handed and then stops with them. The
laptop's touchpad is driven by libinput, which has no coasting of its own, so a
flick would still end with the fingers. The shell therefore injects a short
momentum script into the Manager: it keeps a burst's velocity and, once the
wheel goes quiet, keeps the container under the pointer scrolling with a
per-millisecond decay. A wheel the app handled itself is left alone, as are the
wardrobe's canvases (they already glide). `JAWNOS_MOMENTUM=0` in
`~/.config/jawnos/qt.env` turns it off.

## Desktop engines: Qt WebEngine (default), WebKitGTK and Jawnternet (opt-in)

The desktop shell's default engine is **Qt WebEngine** (Chromium): it has the
reference WebRTC implementation the chat and the screening's Connect me need,
and it is the engine family Android's WebView already uses. **WebKitGTK** is
the opt-in second engine (the GTK panel in `gtk_panel.py` over the view in
`gtk_shell.py`), chosen in either control panel's Settings card or on the
command line. The own **Jawnternet** engine (`jawn-web`) is the opt-in third engine: it is
offered only when the staged `perl/web/jawn-web` host is built (`perl
scripts/build_web.pl`), and the launcher dispatches to its desktop shell
adapter (job 00000248); `auto` never picks it. When the own engine is
chosen, `desktop/jawnos_desktop/jawn_web_shell.py` fetches the Manager through
the desktop ticket session, proxies it (HTTP and the live WebSocket) to the
staged `perl/web/jawn-web host` view with the house bridge shim, and requires
a Wayland session today (the engine has no X11 host, so the laptop's XFCE/X11
needs Sway/the compositor or the render path). Both panels save the choice to
the same `engine` setting and offer a restart into it; until the jawn-web
adapter is verified on the laptop, choosing jawn-web in either panel and
saving shows an alert that says "not ready yet" and keeps the previously
saved engine. The precedence is
`--engine` flag, then `JAWNOS_DESKTOP_ENGINE`, then the saved setting, then
auto. `jawnternet` is accepted everywhere an engine name is read as an alias
spelling of `jawn-web` and stored as `jawn-web`; the panels show the display
name **Jawnternet** (job 649) while the flag, settings and staged host keep
the technical name. Ladybird is deferred — it cannot be embedded yet — and the launcher
refuses it by name.

The GTK window opens on the JawnOS view, as the Qt shell does, and starts jawn
when it is down (`--no-start` leaves it alone); its control panel is the
`--panel` flag, the page's start-menu admin icon, or Ctrl+Shift+D (its tray
menu's **Show Dashboard** comes back to it too).

The desktop is **one window per user**: a second `jawnos-desktop` (or
`jawnos-qt`) launch asks the running window to raise and focus itself over a
user-only local socket (`$XDG_STATE_HOME/jawnos/desktop-control.sock`, mode
0600, or `$JAWNOS_DESKTOP_SOCKET`) and exits, instead of putting up a duplicate
Manager view on the same profile with its own tray and supervisor. The socket
takes only `focus` and `ping` and is out of band — no page can see it. The
one-off launches never join it: `--probe` measures a build and exits, and the
`--call` RTC sidecar is its own window beside a running shell. To run a second
window anyway, launch with `JAWNOS_DESKTOP_SINGLE_INSTANCE=0`.

WebKitGTK's WebRTC is build-dependent and **probed, not assumed**: the shells
publish `window.JawnDesktop.engine` (capabilities) at document start and the
GTK shell corrects it from a page probe after the first load. Debian's
WebKitGTK build has no `RTCPeerConnection` at all (measured 2026-12, see
`docs/webengine-interface.md`); where the probe finds no RTC, Connect me and
the call buttons open a **Qt sidecar window** (`jawnos-desktop --engine qt
--call <id>`, spawned over the bridge) instead of a peer connection that
cannot exist. Measure any machine before choosing:

    sudo pacman -S pyside6 qt6-webengine qt6-wayland        # Arch
    sudo apt install python3-pyside6.qtwebenginewidgets    # Debian 13
    sudo pacman -S python-gobject webkit2gtk-4.1            # Arch, WebKitGTK
    sudo apt install python3-gi gir1.2-webkit2-4.1          # Debian, WebKitGTK
    ./jawnos-desktop                  # the saved engine (Qt by default)
    ./jawnos-desktop --engine auto    # Qt if installed, else WebKitGTK
    ./jawnos-desktop --engine qt      # explicit Qt WebEngine
    ./jawnos-desktop --engine webkit  # explicit WebKitGTK
    ./jawnos-desktop --engine jawn-web  # Jawnternet, the own engine (host must be built; `jawnternet` alias works too)
    ./jawnos-desktop --power-saver    # let Chromium throttle a hidden view
    ./desktop/jawnos-qt --url https://<house>:3000/manager
    ./desktop/jawnos-qt --probe       # WebRTC, media and bridge support
    ./jawnos-desktop --engine webkit --probe   # the same facts for WebKitGTK

On mains the shell keeps a hidden or occluded window fully live: it sets
`--disable-background-timer-throttling`, `--disable-backgrounding-occluded-windows`,
`--disable-renderer-backgrounding` and
`--disable-features=IntensiveWakeUpThrottling,CalculateNativeWinOcclusion`, so the
Manager's socket beats and revision handling keep running while another window is
in front. That is intentional - a backlog used to fire all at once on return.
On battery (or with `--power-saver` / `JAWNOS_DESKTOP_POWER=1`) it omits those
switches and lets Chromium throttle the hidden view, spending less of the
battery; the page's own visibility handling (`public/js/manager/websocket.js`)
rebuilds the socket and re-syncs when the window comes back. A battery is
detected as any `/sys/class/power_supply/*` with type `Battery` and status
`Discharging`; `JAWNOS_DESKTOP_POWER=0` keeps the live path on battery too.

A renderer is a separate Chromium process: under memory pressure earlyoom can
`SIGTERM` it, and Blink can trap it with `int3` (SIGTRAP). The window and the
shell survive a dead renderer, so the page is reloaded after a short pause (with
a slower retry when the page kills several renderers in a row) instead of
leaving the black ground it was painted with.

It uses the same stored ticket as always: loading the ticket URL
mints the session cookie, and the shell then loads the Manager on that host.
The profile (`~/.config/jawnos/qt-webengine`) keeps the cookie across launches.
Certificate errors are accepted for the house's self-signed certificate, and
microphone/camera requests are granted to the page. A Manager page may ask for
the desktop's screens and windows and choose one from its own list; any other
request is answered with the first screen, with no picker, for the house's own
origins. Qt 6.8 and 6.12 spell web
permissions differently; both the `permissionRequested`/`QWebEnginePermission`
path and the older `featurePermissionRequested` one are handled. `--probe` is
also the regression check in `t/185-desktop-qt-shell.t`, which skips on a
machine without the PySide6 package.

It is a full shell, not only a view. The page bridge
(`window.webkit.messageHandlers.jawnos`, forwarded over QWebChannel) keeps the
app key, peer Manager windows, the native Browse window and media keep-awake
working. The shell supervises jawn (start/stop/restart, the version restart and
the desktop self-update), keeps a tray when the desktop provides one, and
handles F11 and a page's own fullscreen request. On Sway it points Qt and
Chromium at Wayland (`QT_QPA_PLATFORM=wayland`, `--ozone-platform-hint=auto`)
unless those are already set.

On the first Qt run it copies the removed GTK shell's page layout out of
WebKit's per-origin store (`~/.local/share/jawnos-desktop/localstorage/https_<host>_<port>.localstorage`)
into the Qt profile - `layout`, `background_images`, `dock_icons`,
`window_places` and the rest - once, marked so later Qt changes are kept. The
live tab id is deliberately not copied. `device_uuid` is: it is this machine's
own device identity, the one the app key is paired with, and the app-required
page needs it to sign in. An older Qt profile that was migrated without it is
seeded once at document start (`__jawn_device_seeded`). The window geometry,
maximized and fullscreen state come from `~/.config/jawnos/desktop.json` and are
written back on close.

A fresh profile still lands on the padlock Gate. The **Qt control panel** is
the admin window: the tray's **Control panel** item, or the page's start-menu
admin icon. It carries the supervisor's controls (tailnet start/stop, the BLE
autostart setting, ticket import, the app update, the log) in the desktop's
look — black ground, rounded cards with upper-case section headers, the jawn
yellow for the primary action, and a coloured dot beside each live status line —
so it reads like the Android dashboard. The tray badge carries the same state
dot: green running, amber starting/restarting, red stopped. Its menu has no
browser item; **Open in browser** stays a button in the panel's Open card.
PySide6 with Qt WebEngine is a hard requirement; the only remaining PyGObject
use is the BLE daemon's GLib main loop (not GTK). The Arch live image installs
`pyside6`, `qt6-webengine`, `qt6-wayland` and `layer-shell-qt`
(`desktop/mkosi/mkosi.conf`).

The **session bar** (`desktop/jawnos-shell`, `jawnos_desktop/shell.py`) is Qt
too. On Wayland it takes the same wlr-layer-shell top layer, top/left/right
anchors, exclusive zone and keyboard mode as the old GTK bar: layer-shell-qt
has no C API, so `shell.py` resolves its C++ setters with a small ctypes shim
and passes the QWindow PySide6 created. Install `layer-shell-qt` for that path.
Without the package, on X11, or on a compositor without wlr-layer-shell, the bar
falls back to a frameless always-on-top window: on Sway it asks `swaymsg` to
float it at 0,0, size it to the output and make it sticky (lowering Sway's
floating minimum height when the bar is shorter than 50px). That overlays
windows instead of reserving an exclusive zone, and a fullscreen window covers
it. On the layer-shell path the exclusive zone is unchanged, so a fullscreen
JawnOS window still has the bar over it.

## Browse window

The Internet app's **Browse** half is a native Qt WebEngine window, started
with `./desktop/jawnos-browse` (the manager page reaches the same launcher
through `JawnBrowse.open`). It is a real browser, not a manager view: tabs, an
address bar that also searches a phrase, back/forward/reload/stop, home,
find-in-page, downloads, a local history, new-window popups as tabs, and the
same keyboard shortcuts as before (Ctrl+L/T/W/F/G, F5/Ctrl+R, Alt+Left/Right,
Alt+Home; Esc leaves bug mode, closes find, or stops a load).

It keeps a **separate, named profile** — `QWebEngineProfile("jawnos-browse")`
under `~/.config/jawnos/browse-webengine` — so its cookies are never the
manager view's (`jawnos`). That is what makes Browse
independent: signing into a site there does not touch the manager session. The
window accepts the house's self-signed certificate (the same exception the Qt
shell makes) and grants microphone/camera capture; for the house's own origins
only, a screen share is answered with the first screen, with no picker. Other
permissions are denied. It calls `gpu.prepare_env()` before the `QApplication`
exists, so the
same Chromium GPU flags apply.

Browse is **one window per user**: a second `jawnos-browse --url ...` (or the
Guide asking for `jawnos-browse`) hands its address to the running window over
a user-only local socket (`$XDG_STATE_HOME/jawnos/browse-control.sock`, mode
0600, or `$JAWNOS_BROWSE_SOCKET`) and exits, so the same signed-in profile and
history stay in one place. The socket also serves the Guide's page snapshot
(`read`: URL, title, loading state, capped visible text and keyed controls) and
its closed action set (`click`, `hover`, `fill`, `type`, `select`, `key`,
`scroll`, `back`, `forward`, `reload`, `search`, `open`, `sitemap`), with a fresh read
after every action; destructive controls, password or file fields, delete /
backspace and ctrl/alt/meta keys are refused. `sitemap` resolves a title from the
site's sitemap.xml (robots.txt and sitemap index followed) and opens an exact
match, otherwise it names the closest matches; a successful lookup is cached
for 10 minutes. It is out of band — no page
can see or call it — and the measure and check modes never join it. The
contract is `docs/internet-contract.md` section 12.

The page bridge (`window.webkit.messageHandlers.*`, forwarded over
QWebChannel) carries media state for keep-awake, the local ad-block picker and
(in measure mode) the measure picker. It deliberately has **no app-key or
manager-window actions**: a public page loaded in Browse cannot borrow the
desktop app's identity. The ad-block picker runs in an isolated Qt script
world; it reaches Python through a DOM event and the selector is validated
again there. Site visits still post `kind=site` usage spans through the stored
ticket, as before. `--mode measure` is unchanged: pick an element, the live
document goes to `/manager/web/measure/live`, and the returned candidates are
shown in a dialog.

## App and site time

`desktop/jawnos-usage` records the focused app as `kind=app` usage and, when a
browser is focused, the address-bar site as `kind=site`. Under Sway it
subscribes to Sway's IPC; on the JawnOS compositor it polls the compositor's
`list` IPC and ignores hidden, minimized, unmapped, occluded or unbound
surface rows; under X11 it reads
`_NET_ACTIVE_WINDOW`, `WM_CLASS` and the window title with `xprop` (the
`xorg-xprop` / `x11-utils` / `xorg-x11-utils` package) and polls once a second.
`--source auto` prefers the compositor or Sway when its socket is present and
otherwise X11; `--source compositor`, `--source sway` or `--source x11` forces
one. Other Wayland compositors have no generic focus API, so auto leaves
them alone rather than recording only their XWayland windows. A Sway session
starts it in `desktop/wayland/sway.conf`; on X11, `jawnosctl autostart enable`
writes an XDG autostart entry for it (the entry is skipped under Sway, where
`sway.conf` already starts the watcher). Private windows, lock screens and a
paused or blocked accessibility setting record nothing. The site URL comes from
`scripts/accessibility_linux.pl --active`, the same AT-SPI reader the Configure
pill uses. After each flush the watcher hashes its own source, the Linux reader
and the tree's `VERSION`; when any moves it flushes, releases its lock and
re-execs itself, so a pull or version bump does not leave old code running
until the next login. `install.sh --systemd` also installs
`jawnos-usage.service` with `Restart=always` as a second safety net; it exits 3
when another watcher holds the single-instance lock and 4 when the login has no
Sway/X11 focus source yet, and `RestartPreventExitStatus` keeps systemd from
spinning on either. The XDG entry stays as the fallback for a user manager that
starts before the display environment exists; the single-instance lock lets one
starter win, and the loser's exit 3 is not restarted.

## Windows

The Windows `Setup.exe` opens the Manager in a **WebView2** window with a tray
(`installer/windows/JawnOSShell.cs`, compiled into `webview\` by
`prepare-webview.ps1`). WebView2 is the same Chromium engine family as Qt
WebEngine and renders where Qt WebEngine cannot create a GL context. The shell
signs in from the ticket `install.ps1` mints with
`perl scripts\app_ticket.pl desktop --save` — the same ticket the Linux shell
uses — keeps the profile and its cookie under `%LOCALAPPDATA%\JawnOS\webview2`,
and starts jawn from the tray when it is down. Closing the window hides to the
tray, and a second launch shows the first window. The Evergreen WebView2
runtime is the machine's: Windows 11 ships it, and a machine without it falls
back to the Qt shell below (when the payload carries `runtime\python`), then to
the browser, as before.

A payload built with `-PythonDir` also carries the Qt shell: `launch.ps1`
starts `runtime\python\pythonw.exe` on
`app\desktop\jawnos-desktop --tray`, which starts jawn if it is down, keeps
the tray, and stores the ticket with DPAPI after the Manager proves it. A
payload built without `-PythonDir` still installs and still gets the WebView2
window; only the Qt fallback is absent.

What differs from Linux is the platform layer, not the UI:

| Surface | Windows |
|---|---|
| Window | WebView2 (`webview\JawnOSShell.exe`), then Qt when bundled |
| Paths | `%APPDATA%\JawnOS`, `%LOCALAPPDATA%\JawnOS\state` |
| Start/stop | `DETACHED_PROCESS` spawn, `~/.president/pid` liveness, `taskkill /T /F` |
| Ticket | WebView2 profile cookie, or DPAPI (`ticket.dpapi`) in the Qt shell |
| BLE bridge | not available (BlueZ-only); the BLE rows and settings are hidden |
| GPU flags | left to Chromium's D3D/ANGLE; no VA-API probe |

The branches live in `core_paths.py`, `core_process.py`, `core_secrets.py`,
`core_shell.py`, `core_autostart.py` and `gpu.py`. The installer stops a
running shell before an upgrade and stops it again on uninstall.

Building the bundle: `build-portable.ps1 -RuntimeDir <strawberry> [-PythonDir
<CPython with PySide6>]` builds `webview\` first (downloads the pinned
WebView2 SDK and compiles the shell), then validates `pythonw.exe` and both Qt
WebEngine bindings before copying the runtime to `runtime\python`. macOS
remains P2; the plan is `docs/platform-roadmap.md`.
