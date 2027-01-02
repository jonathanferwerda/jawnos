# Roadmap / handoff

> **This is the feature plan, not the architecture.** The season plan is `docs/roadmap.md`.
> Sections: Termux exit (done) · House key · Phone — calling & messaging · Phone — assistant ·
> Chat/mailbox · Contacts & identity · Native Android app · Desktop · Gate/login · JawnOS as the
> OS/session · Data & records · Devices & networks · Handheld · T-Deck · Shopping & warehouse ·
> Platforms & multi-user · Coding nightly · Cross-cutting · OS backbones.
>
> **Scope (2026-12-08).** This document owns the feature plan and the multi-user/identity design.
> Native ports and installers are `docs/platform-roadmap.md`; the hub, tailnet and containers are
> `docs/infrastructure-roadmap.md`; ASR is `docs/transcription-roadmap.md`. The sections below that
> touch those subjects are summaries and pointers, not a second plan.

The remaining plan, refreshed against the tree at **v0.1.4850** (2026-12-08). Done
work is marked so it is not redone; everything unmarked is still to do, unless its own
entry carries a later date.

---

## Termux exit (done 2026-11-01)

All milestones landed. `scripts/termux_ledger.pl --check` reports **0 call
sites / 0 commands**; `t/20-termux-ledger.t` pins that zero. The long-form
roadmap was deleted once this summary was in place.

- **Host.** The app is `com.jawnos` (build 1395 / 0.118.397 on 2026-12-08;
  build 1249 / 0.118.250 at the exit), targetSdk 36, no `sharedUserId` and no
  `termux-*` command anywhere in the tree. Every device command is answered by
  `DeviceService` on loopback `127.0.0.1:46000` with
  `$HOME/.jawn/device.token`; the API app is retired. The first-run wizard now
  opens its browser through the same `open.url` method. The shared and app
  modules are BSD-2 after the 2026-12-30 clean-room rewrite; the app now lives
  at `android/` in this tree and old GPL-3 APK source remains at
  https://github.com/jonathanferwerda/termux-app.
- **Runtime.** A clean install unpacks a pinned core archive into `$PREFIX` — no
  bootstrap, no `pkg`/`apt`/`dpkg`. At the exit the pins were
  `jawnrt-aarch64-0.1.1750.zip` (31,311,461 B, built `--no-bin`; was
  69,360,792 B at `0.1.1706`) and `jawnrt-x86_64-0.1.1702.zip` (unchanged).
  Executables ship as `jniLibs` and `JawnRuntimeBins.ensure()` re-points the
  `$PREFIX/bin` symlinks at every app start. `git` is deliberately bundled because the first run and the 30-minute
  code sync are git operations. Optional **parts** are separate, independently
  versioned archives in the same pin (`parts.aarch64`, all `min_core 0.1.1750`):
  `video` (`jawnrt-aarch64-video-0.1.1750.zip`, 38,049,353 B, ffmpeg/ffprobe +
  the codec stack), `media` (`jawnrt-aarch64-media-0.1.1750.zip`, 27,838,364 B,
  ImageMagick 7.1.2-35 + its delegates) and `ocr`
  (`jawnrt-aarch64-ocr-0.1.1750.zip`, 16,151,930 B, Tesseract 5.5.4 + eng
  tessdata). The core is the boot set only (perl, sqlite3, openssl, curl, git,
  ssh/sshd, coreutils, 3044 entries); core+video is 69,360,814 B, about the old
  core alone. Parts unpack additively into the same prefix and never carry a
  core path; schema, ownership, update/rollback and the Java contract are in
  [`docs/runtime-parts.md`](runtime-parts.md). `runtime_build.pl --part`,
  `runtime_native_bins.pl --zip PART=FILE` and `app_publish.pl` handle them. The
  current app assets (2026-12-08) pin **0.1.4600**: `jawnrt-aarch64-0.1.4600.zip`
  (31,337,451 B), `jawnrt-x86_64-0.1.4600.zip` (91,886,000 B), and the
  `media`/`ocr`/`video` parts at `min_core 0.1.4600`.
- **Distribution.** One release key (`.secrets/jawnos-release.jks`), the GitHub
  `releases` tag as the channel, and `scripts/app_build.pl --release` →
  `app_publish.pl` → `app_migrate.pl` for build, publish and device cut-over.
- **Follow-ups, none blocking:** a Piper voice pack for one voice across
  machines; ~~the Java side of runtime parts~~ (landed in app 0.118.253:
  `JawnRuntime.syncPartsInBackground` downloads and unpacks them with
  `.jawnrt-part-` markers); re-proving the x86_64 runtime and emulator at
  targetSdk 36; the in-app PackageInstaller update path against Play Protect
  (adb path is handled by `app_migrate.pl`).
  Play as a channel is being reconsidered separately, which supersedes the
  roadmap's "not viable" decision if it goes ahead.

---

## House key (operational finish)

Phase 2 is implemented and drilled (v0.1.940–v0.1.959). The remaining items are operational, not
code: `docs/AGENTS-roadmap.md` ("House key — operational finish") is the list, and
`docs/house-key-phase2.md` is the detail.

## Phone — calling & messaging

Done: native call screen (avatar, name over number, Answer/Decline, wake-on-ring);
the app records each call once and the house files it (one appointment per call);
incoming/outgoing/missed → appointment on the caller's own app; Box Office
blacklist + two-press Block; caller-ID (Call screening) role; Voicemail-style
"respond via message" service; ringtones (`ring.mp3` etc.) + custom sound upload,
and the **Ringtone** pane (Ring, Chime, Sonar) now plays the house's chosen
sound on a live call - the call's appointment is written at the ring, so the
Alarm loop can fire for it; a group picture message names its other people
under the bubble, and a picture part gets a small preview before it is sealed;
Known/Recent/Blocked/All panes; multi-line contacts (a second number resolves to
the person); and the messages role — the Chat header's **Be the messages app**
button asks Android for `ROLE_SMS` (`JawnSms`), so SMS can be set from the app or
Settings without an adb grant. The Android assistant launch extras
(`jawn_assistant_listen` / `jawn_assistant_ask`) open the Guide through
`helpOpenAndAsk` in `public/js/manager/help/01_music_speech.js`: the extras
object or JSON is read once, the coding mode is cleared, the Guide opens and
the existing chat-ingest (question text) or empty-box ask (mic) path runs; the
sms/dial launch extras still pass through (`t/2347-help-open-and-ask.t`, job
00000142).

Still to do:
- **Lock-screen capture from the real device** — we have mock geometry only;
  take a real capture.
- **MMS on a real handset** — observed 2026-12-02 on the SM-S721W (build
  1377 / 0.118.379). **Bridge send passes:** a hand-run console command
  with a real parts array wrote a sent row (`content://mms` `_id=216`,
  thread 3) with its `image/jpeg` and `text/plain` parts, and the carrier
  looped it back. **The relay's parts handoff is fixed:** `sms_mms_command`
  (`lib/JawnOS/Manager/Part31.pm`) still JSON-encodes `$parts` with
  `json_chars`, but the console router
  (`public/js/manager/websocket/00_console_router.js`) now `JSON.parse`s a
  string part before `jawnSmsMms` (an array passes through), and
  `t/185-console-router.t` pins it (v0.1.4336). **Inbound's manifest fix landed
  in the app:** 0.118.380 / build 1378 moved `JawnMmsPush` and
  `JawnMmsReceiver` to `com.jawnos.app`; the newest published build is
  1395 / 0.118.397. What is left is the handset observation: send from the real
  composer and watch a WAP push download into the inbox row in Chat. A group
  MMS still needs a second sanctioned test number; the group thread itself is
  built (`mms:<thread>`, `mailws_group_addresses`), so that clause is no longer
  open.
- **Native halves are in** — photo/video/audio (`JawnCamera`, `DeviceService`),
  contacts (`JawnContactsBridge`) and the call log (`telephony.call_log`) come
  from the app, and the phone/camera JS drives those bridges directly. Verify the
  log pane is current against the app's own `JawnInCallService` record.
- **Wider messaging** — MMS (above), RCS, and possibly relaying Facebook Messenger.
- **Native contacts/calls already partly done** — finish: names/numbers of unsaved
  people arrive as their own app, then get renamed/merged (merge panel below).
- **WebRTC as the road** (the eventual answer, replacing Bluetooth HFP):
  - The relay/SFU half is `docs/infrastructure-roadmap.md` P7; coturn and the LiveKit SFU are live
    there, and this section is the app side.
  - phone ↔ guests/residents through their ticket — one transport per person.
  - a `webrtc` entry in the chat transport dropdown (webrtc joins chat/sms/lora). App-side dropdown, per-person marking and the explicit not-connected state landed 2026-12-27 (job 00000139); the live RTC transport and laptop audio relay remain as the next slice (00000140).
  - route call audio to the laptop (remote_machines).
- **Test VOIP** — a free service to call in from another number (Fongo is installed
  on the handset as the current other-number path).

## Chat / mailbox deconsolidation

Done: **Phone**, **Email**, **Chat** split into their own apps; the appointment
Connect group's Chat button opens a person's one conversation in-window with a
back button; friends list = one row per person with every line; per-line sms
choice in the transport dropdown; history under any of a person's numbers
re-files onto their ticket thread. The **Email** window is now a mail client of
its own - a folder rail, the message list beside it, Compose in the toolbar, and
a message or a draft in a reading pane - with its styling scoped to
`.wind[app="email"]` (the shared conversation partial is kept for the thread) so
Mailbox and Chat are untouched. Switching a folder or an address refreshes just
the list in place: the shared `mailMaker()` used to send the split apps to
`/manager/mailbox`, which answered `app="mailbox"` and made a *second* window.
The Email window reads and writes in a pane of its own with a **Back** button
(not the window drawer) and carries the ordinary client kit: **Reply / Reply all
/ Forward** with the original quoted and `Re:`/`Fwd:` on the subject, **Cc** and
**Bcc** (new `mailbox` columns), a list **search**, unread bolding, and a **Send**
that goes out at once over the account's own SMTP rather than through the
`email_sender` utility (kept for lists). Letters that answer one another are
grouped into one **thread** row (a `thread` key of subject + party) and open as
the whole exchange; a message can be **starred**, marked **unread** or
**archived** (Starred and Archive folders in the rail), and incoming **Cc** is
parsed now, so a carbon copy someone else sent is shown too. A thread follows
the **message headers** (`Message-ID`/`In-Reply-To`/`References`) where they
exist, so a reply stays in its thread even if its subject changes. The reading
pane's **Move** is a folder menu (Inbox, Archive, Drafts, Trash), **attachments
open** as links, and the split mail windows now **restore on a page refresh**
(`appWindowOpener` grew email/chat/pen branches instead of falling to the
  appointment path). The rename-merge panel carries a **Select non-defaults**
  button that restores every setting row to the non-default side it pre-selected.
  A plain **Messages** home in Chat lists the sms conversations that are not a
  person thread and opens them without creating a contact (job 00000143).

Still to do:
- **Pen** — its own window and help topic landed (`templates/apps/pen.html.ep`,
  `public/js/manager/pen.js`); its start-menu entry and `$known_appts` row landed
  **2026-12-10**.
- **LoRa** — consolidated into Chat: the LoRaWAN section stays in the chat
  dropdown/Sections list and the start-menu shortcut that deep-linked to it was
  dropped (2026-12-11). There is no separate LoRa app.
- **`$gb::known_appts`** — `pen` is in the map (2026-12-10); `lora` is deliberately
  not, because LoRa is a section of Chat rather than an app, and an entry would put
  a dead app in Folders and the taskbar. `phone`, `email` and `chat` were already
  there.

## Contacts & identity

Done: typed **Phones**/**Emails** abilities (Mobile/Home/Work/Custom) beside the
plain row; lookups (calls, tickets, mail, in-call naming) match the list too;
contact sync fills the list instead of overwriting; the rename-merge panel drops
window state and always shows contacts either side holds; an unknown number can
be assigned to a person from Chat (header + on the conversation or the Unknown
number row, searching non-private people) and contact sync reassigns its
messages when a stranger's number is named in the phone's address book
(`phone_number_assign`); assigning a number also writes that person into the
phone's own address book through the native `contact.save` bridge, and the
phone's telephone check writes person lines added on another machine into the
address book and folds any bare-number ghost into the person; an unchanged tick
is only a local cache digest compare, so the sync costs nothing between real
changes. A blocked number that is later named keeps the block on the number:
`phone_blocked` shows the person's current name (over a blank or stale blacklist
label), the phone is still handed the number, the number's cancelled calls stay
out of Recent, and the `ignore` event files the call as a cancelled phone
appointment under the person's app (`t/phone-blacklist-named.t`).

Still to do:
- Unknown→known flow polish: the number-app → person rename/merge is in place;
  make the "keep existing vs keep new per setting" screen reachable on mobile
  (it is; verify) and consider the select-all shortcut above.

## Native app (Android) — `android/` in this tree

**Every APK change bumps `versionCode` and is published** (`perl scripts/app_build.pl`
then `perl scripts/app_publish.pl`). The staged and published build here is
**1395 / 0.118.397** (`releases/app_release.json`).

Landed since this note: the notification badge (`JawnNotifyReceiver` posts jawn's
notifications on the app's own channel), the status/nav-bar option
(`JawnDashboardActivity`), native camera/video/audio (`JawnCamera`,
`DeviceService`, driven from `camera.js` and the appointment buttons), native NFC
(`JawnNfcBridge` arms reader mode so a tap reaches the page), and the unreachable
gate fallback (logo-with-glow splash plus an Admin Panel button after 700 ms).

Still to do:
- **WebUSB** — enable it (a MIDI keyboard is planned).
- **Permissions** — the web app half reported `navigator.*` not working; verify
  geolocation/camera/mic/notifications grants in the WebView.
- **Default apps** — Phone is settable; SMS is requested through the app's
  `ROLE_SMS` prompt from the Chat header (see Phone above).

## Desktop — `desktop/`

Done: splash, black background, GitHub auto-update, APK-style version numbering,
an update **button** (not a background refresh while working).

Still to do:
- Make the desktop **as beautiful as the Android app** (visual pass).
- The Guide associate on desktop: confirm the mic permissions and that the
  "hey jawn" requirement is gone; the close button had a drag bug (check).

Landed since this note: the desktop permission prompts match the app's, with
geolocation granted only when a real receiver is present
(`desktop/jawnos_desktop/gps.py`), so the ISP's low-accuracy position is still
ignored.

## Gate / startup / login

Done/known: ticket URL mints the session; the tablet gate stuck fixes landed;
the redirect animation and logo work. The already-signed-in landing now
bypasses the box-office splash: when the browser holds an approved session, the
ticket door answers a direct redirect to `/manager` (or the ticket's `next`
path) after the usual ticket verification and access-log update
(`lib/JawnOS/Controller/box_office_misc.pm` action_14382,
`t/2346-login-fast-path.t`). Measured 0.660 ms average per held-session
redirect over 500 calls in the test, against the splash's 350 ms client timer
then redirect; a fresh sign-in still gets the logo splash and an invalid ticket
still gets the denial page.

Still to do:
- **The padlock is a server-side gate now (P0, v0.1.802+).** Shadow logs what
  it would refuse; Enforce answers `423` and the locked page. The session-level
  work (P1/P2) below is what remains.

Landed since this note: the gate carries the Admin Panel button and the logo, and
the app shows the logo-with-glow splash with an Admin Panel button when jawn does
not answer within 700 ms (`JawnWebViewActivity`).

## JawnOS as the OS / session — the real gate

The padlock is the **only** thing between a person sitting at an otherwise wide
open desktop and every house record, so it cannot stay a browser overlay. Until
v0.1.802 it was one: `authentication_passer` noticed that `pl_time` had expired
and called `lock_session`, but the request still returned its data underneath,
so anything that could reach `/manager/...` or hold the websocket read the house
behind the lock screen. **P0 closed that in v0.1.802** (deny by default, `423`
and the locked page; the websocket drops data pushes). What remains is the
session-level work, P1/P2 below. The old dial was 1,728 combinations and awkward
with a mouse (it committed only once the pointer passed the digit), and the
phone QR was a bearer token on a screen — a photo of it worked for 10–20 s.
**Both are gone** (v0.1.804): neither was a gate, so they were removed rather
than polished.

Decision: **the session is the gate**. JawnOS boots to a greeter, then a
**Treeland (Wayland) session** whose lock screen is `ext-session-lock-v1`; jawn
runs as a **service under its own user**, and the UI talks to it over a socket
with peer-credential checks. A locked session **denies data**; it does not
decorate it. The camera/phone-image path the user likes stays as an **opt-in
fallback**, never as the only way in.

### Unlock: device signature only; the paper code is the emergency

The primary unlock is the phone already in the person's hand: a paired device
signs a nonce with the Ed25519 key it already has, and the server verifies it
against `paired_devices.pubkey`. No typing, no dial, nothing to photograph.

- Reuse `public/js/device.js` (non-extractable WebCrypto Ed25519 key in
  IndexedDB `jawn_device` / `device_key`) and `subs::signature_verify`.
- New message: `padlock-unlock\n<uuid>\n<nonce>`. Nonce from
  `POST /manager/security/padlock_challenge`, **single use**, **60 s**, bound to
  the device uuid and the requesting address; `POST /manager/security/padlock_unlock`
  verifies it, clears `pl_time`, and broadcasts `padlock_open` to every tab.
- Only a **paired, active** device may sign. Failures are logged and
  rate-limited (five per address per five minutes) so the nonce endpoint is not
  a free oracle; the dial's `padlock_pulls` stays separate.
- Only a **remote** device may sign: a request from this machine itself is
  refused (`padlock_request_is_local`), so the locked screen cannot open its own
  door with the key it holds. The paper code is the lost-phone path.
- A screen locking shows its own lock screen and no longer broadcasts the
  unlock page to every device (that auto-navigation added history entries and
  left images stale when a phone woke). The person presses **Unlock** on the
  locked screen; the house writes a short-lived request and prompts paired
  phones/laptops **in place**. The device that confirms keeps its page and
  history: it confirms with the app's native fingerprint prompt or WebAuthn
  where available (v0.1.816) and signs the nonce (v0.1.810) for the named
  screen. A phone that was asleep finds the request in `padlock_state` on its
  next connection and is never sent to another page. The taskbar padlock locks
  **this screen** with one tap and the **whole house** with a double tap
  (v0.1.816). A single-screen lock is a per-device row; a whole-house lock is
  the house stamp. Unlocking a screen after a whole-house lock gives that
  screen its own timer and leaves the others locked (v0.1.816). The inactivity
  timeout is the other whole-house lock.
- **The dial and the camera/QR key were removed in v0.1.804.** The dial's
  handler, the QR canvas, the rotation timer, the camera watch/poll and its
  `/frame` and `/active` routes are gone (the routes answer "disabled").
  `padlock_phone_show` only sends the request (and stores it for a waking
  device); it cannot unlock. The recovery code stays as the only other way in.

### Emergency: paper code **and** FDE (both)

- **FDE = full-disk encryption.** LUKS2 on the system disk: the disk is
  ciphertext without the key, so pulling the drive or booting a USB stick does
  not read the house. It does **not** protect a machine that is already unlocked
  and running — that is exactly the session gate's job — and it does not help
  against someone who knows the passphrase. Enrol the TPM2 for normal boots
  (`systemd-cryptenroll --tpm2-device=auto`) **plus** a passphrase for recovery.
- **Paper recovery code** is the app-level reset: one long random code, printed
  and kept offline, stored as a sealed verifier (it must unwrap the house key,
  so it cannot be a one-way hash), and accepted only at the gate with a
  per-address throttle. It clears the padlock; it does not decrypt the disk.

### Phases

**P0 — make the lock real (server-side).** This is the piece that matters even
before any compositor work, and it is small.
- Ship a **shadow gate** first (`padlock_gate=shadow`): compute the deny-list and
  log what it *would* block, while still serving. Flip to enforcing only after
  the log is clean and the paper unlock has been rehearsed. This is what makes
  P0 testable on the live machine without risking a lockout.
- Deny by default in `authentication_passer` / `hooks.pl` while `pl_time` is
  expired. Allow only: the lock page, the unlock endpoints, static assets
  (`/css`, `/js`, `/images`, `/icons`, `/sounds`, `/favicon`), `/manager/ws`,
  `/box_office`, `/manager/health`. JSON/XHR gets `423 Locked`; a document gets
  the minimal lock page. `/manager` itself renders the lock, not the app.
- Stop the **websocket** leaking while locked: no data fan-out to a locked tab
  (or drop the socket); the unlock broadcast is the first thing it sees.
- Device-signature unlock as above; keep `lock_session`'s early-return list for
  the watcher/key routes, and add every new polling route to it.
- Recovery code, and **test that path first** — deploy the gate only after a
  deliberate "lock it, unlock it with paper" rehearsal, so a bug cannot lock the
  user out of a running machine.
- Already done and kept: auto-show on the phone (v0.1.792), rejoin after sleep
  (v0.1.794), no re-expiry after a concurrent unlock (v0.1.793). The dial and
  the camera watch (v0.1.792) were removed in v0.1.804. A mobile tab that
  connects while a screen is locked reads `padlock_state` and opens the unlock
  page (v0.1.808), so a phone that slept through the lock still gets there. The
  page waits for the person to press **Unlock** (v0.1.810), so the house does
  not open itself while the phone is in use. A manual lock is a row per device
  (`security.level = padlock_device`) and the signature names the target
  (v0.1.811), so only that screen opens. Timers are stored as plain
  milliseconds, readable by every worker, with a decrypt fallback for old rows
  (v0.1.817); the gate reads them directly, with no one-second cache
  (v0.1.818).
  - Lock-screen polish (v0.1.821): the denial image is centred, a fifteen-second
    generated-art screensaver (with the house logo every twenty-two seconds)
    yields to any mouse or key, the locked page offers a local `fprintd`
    fingerprint, and the Android app carries a native `BiometricPrompt` bridge
    (app v0.118.49 / versionCode 1048).
- **Landed in v0.1.802.** Shadow logged real requests and still served;
  Enforce answered a document with `423` and the locked page; the dial (since
  removed) unlocked; the websocket drops data pushes while locked; a throwaway
  paired device completed challenge/sign/login and its valid padlock signature
  was refused as local.
- **Remote signature proven live in v0.1.804.** A throwaway key generated on the
  phone and paired from the laptop completed challenge/sign/unlock from
  `192.0.2.4`; the log recorded `padlock: opened by Phone Probe`, and the probe
  device was then revoked. The default is now **Enforce**, seeded at boot for a
  house that has a paper recovery code (so a fresh house cannot lock itself out).
  The paper-code success path stays unexercised because the existing recovery
  code was left untouched.

**P1 — greetd greeter.** Boot to **greetd** (no autologin) with a JawnOS greeter
that calls the same verifier over the service socket, then starts the session.
The greeter is one verifier with a second front end, not a second auth system.
- jawn becomes a **system service** in its own user; it owns `initial.db` and
  `~/.house.key`. The kiosk user cannot read them (`0700` home, `0600` key, DB
  directory not traversable by that user).
- Socket `/run/jawn/gate.sock`, mode `0660`, group `jawn-gate`; every request
  checks `SO_PEERCRED` (uid/gid) before answering.
- No TTY/VT escape to the data: other VTs either get no login or `nologin`, and
the service refuses a peer that is not in the gate group, so a shell on the
kiosk VT cannot read the house.

**P2 — session lock.** The JawnOS compositor now implements
`ext-session-lock-v1` and ships `jawnos-lock` (the padlock lock screen); idle
timeout and an explicit lock go through the manager's padlock, so a paired
phone or laptop's fingerprint opens it from another device and the page behind
is denied while locked. See `docs/jawnos-compositor-handoff.md`. Treeland is
no longer the lock-screen target; the compositor's own protocol is.

**P3 — custody and at rest.** Service-owned key + peer checks (P1), LUKS/TPM
(above), and the signature as the only remote unlock. The dial and the camera/QR
key were removed in v0.1.804, so there is no fallback to refine: the paper
recovery code is the emergency, and the session gate itself is P1/P2.

**P4 — the image.** An archiso overlay built from `desktop/wayland/`: greetd +
Treeland + the jawn service + greeter/lock client, with FDE, the paper code, a
recovery USB, and signed updates. The desktop app then follows the code sync as
today.

**P5 — multi-user, only if needed.** The signature would have to name a *person*,
not just a device; that needs the canonical person id and per-person containers
from *Platforms & multi-user* below. Do not build it before P0–P2 are honest.

### Treeland findings (2026-10-18)

- `extra/treeland 0.9.1-1` in Arch; wlroots 0.20 + QtQuick.
- Ships a **lock screen** (`src/lockscreen/`, `src/plugins/lockscreen/`,
  `treeland-screensaver-v2`), a **greeter** (`src/greeter/`), and **ddm** as the
  display manager (recommended runtime dependency).
- Implements **`ext-session-lock-v1`** (headers under `/usr/include` in the
  Wayland/wlr/protocol set), so the standard lock client contract exists.
- `treeland-debug` can inspect windows, inject input, and screenshot — enough to
  drive the lock/unlock path in tests.

### Testing as it lands (and the ProDesk display)

Each phase is testable without committing the machine to it:

- **P0 is browser-only.** No boot or display change. Shadow gate first (above);
  keep an SSH session open, use a second browser profile to lock and unlock, and
  rehearse the paper code before enforcing.
- **P1/P2 are an added session, not a replacement.** Register a
  `jawnos-wayland.desktop` session and pick it at the display manager; keep the
  current X11/autologin entry as the default until it passes. From a TTY,
  `dbus-run-session treeland` (or `sway -c …`) is enough to try it.
  Ctrl+Alt+F2 and SSH are the way out.
- **`ext-session-lock-v1` is single-owner**: only the client that created the
  lock can unlock it. If the lock client crashes the session stays locked, so
  test with SSH open and be ready to restart the compositor.
- **P4** goes on a spare disk/USB (or a VM for everything but the monitor),
  never the only installed system.

**The ProDesk monitor.** `xrandr -s 1366x768` is X11-only; under Treeland it does
nothing. It also runs *after* login, so it cannot fix the greeter or the lock
screen — those start before any user script. Put the mode at the layer that
runs first:

- **kernel/GRUB**: `video=<connector>:1366x768@60` on
  `GRUB_CMDLINE_LINUX_DEFAULT` (find the connector with `ls /sys/class/drm/` on
  the ProDesk), plus `GRUB_GFXMODE=1366x768x32` and
  `GRUB_GFXPAYLOAD_LINUX=keep` for a clean console handoff. This reaches the
  greeter and the compositor.
- **compositor**: Sway `output <name> mode 1366x768`; Treeland's output config,
  or `wlr-randr --output <name> --mode 1366x768` to try it live in a session.
- If the monitor's EDID is wrong (the mode is missing rather than merely
  unchosen), use `drm_kms_helper.edid_firmware=` or an EDID emulator. Do **not**
  use `nomodeset` — Wayland needs KMS.

The dev laptop is already LUKS-encrypted (`cryptdevice=` in `/proc/cmdline`);
the ProDesk runbook (`docs/appliance-provisioning.md`) enables TPM 2.0 for
auto-unlock.

### Decision (settled, 2026-10-18)

The strict model was confirmed: **server-side gate + paired-device signature as
the primary + paper code and FDE for emergencies.** P0 is built. The dial and
the camera/QR key were removed in v0.1.804; the signature is the only remote
unlock, and it opened the live house from the phone in the same release. The
gate now defaults to **Enforce** for a house that has a paper recovery code;
Shadow remains available to check the deny list first.

## Data / records

- **Records recovery** — the self-heal that lists appointments a repair shortened
  from the sealed snapshot and restores only the named apps
  (`scripts/records_recover.pl`, `subs::records_recover_scan`/`_apply`,
  `t/98-records-recover.t`). Landed and tested; keep the "leave this app alone"
  silences honest.

## Devices & networks

Done: a scan sweeps each local subnet as well as reading the neighbour table, so
an appliance the machine has never talked to - the printer at 192.0.2.6 - now
appears where the ARP cache alone never listed it (`subs::subnet_sweep`, nmap
with a ping-sweep fallback, private ranges only; only resolved rows are kept, so
a half-resolved ARP entry is not mistaken for a device). The **Dev** panel is
grouped by network: one section per subnet (its address, the machines and
interfaces that reach it) over the device tables, with the machines named once
above. A scan no longer prunes a device it has a reason to keep - one the person
locked, a machine in the mesh, or one carrying a real purpose - so an away
machine (or an away printer) stays listed.

**A device names itself as it joins.** jw, jt and the alarmclock advertise
`_jawnos._tcp` over mDNS (the built-in `ESPmDNS` on the ESP32s, `SimpleMDNS` on
the Pico 2 W) carrying chip_id, name, purpose, model and its abilities; a printer
is recognised the same way from `_ipp._tcp`. `subs::mdns_merge_address` folds
those records into the device row - naming the device, or adding one the
neighbour read missed - and `subs::device_mdns_sync` runs that on a 15-second tick
(`President.pl`), so a plugged-in watch, deck or pico is listed with its purpose
and abilities within seconds and without a Scan. A device with **no WiFi** at all
(a fresh deck) is met by radio instead: `subs::ble_adopt_scan` scans for a board
advertising the Nordic UART service and the server adopts it the moment it names
itself over the link (see T-Deck parity).

**A full scan cadence.** `subs::device_scan_cadence_tick` runs the full Scan (`device_lister(..., 'scan')`, the
same path the Scan button uses, so the subnet sweep runs and locked, mesh and purposeful devices
are kept) on the configured house cadence: the `devices` app setting `scan_cadence` in minutes
(default 30; `0` or `off` turns it off), remembering the sweep time in `scan_last`. The
15-second `'device mdns sync'` job (`perl/jobs.pl`) calls the tick after the mDNS sync, so an
appliance that never advertises mDNS still appears without a manual Scan (`t/device-scan-cadence.t`).

Capability read-model and positive deck routing landed 2026-12-27 (job 00000150):
`subs::device_capability_tokens`, `device_capability_set`,
`device_capabilities_advertised`, the strict `device_has_capability` and the
permissive panel gate `device_supports_action`/`device_filter_actions` normalize
the mDNS TXT `abilities`, `capabilities`/`caps` (comma list, JSON string, array or
hash), `family:detail` tokens and `purpose`. A device that advertises no ability
list is unknown and keeps every current action, so older rows are not emptied;
only an explicitly-capable device has unsupported panel actions hidden. The
LoRa/T-Deck deck matcher (`lorawan_devices`) routes through the strict helper.
The Embedded operator-door GPIO panel stays person-wired by design: the firmware
`JAWNOS_CAPS` string is a board default, not a pin/app allowlist, so configured
relay/servo/IR/media components are not hidden by it. The App panel's camera and
scan media actions, the Dev panel's printer readout and the Embedded panel's IR
remotes now follow `device_supports_action`: a device that advertises capabilities
without one hides that action, while a device with no ability list keeps every
current action (job 00000150).

Still to do:
- Decide the component<->capability mapping if general Embedded pin-app gating is
  wanted; the Embedded GPIO panel itself does not filter user-wired apps.

## Handheld / Controller — Odroid Go Ultra (deferred)

**Started (2026-11-13).** The board now boots a Controller launcher with Games,
a per-console button map and RetroArch, and the house flashes, seeds and recovers
its eMMC (`templates/apps/controller.html.ep`, `/manager/controller`,
`scripts/gou_provision.pl`). What is not built is the **offline game bundle**: a
Controller taking a game and its scores from the house, playing it offline, and
handing the scores back when it reconnects. The same device is also a selectable
**music output**.

**Target hardware.** Odroid Go Ultra Clear: Amlogic S922X, 2 GB RAM, 5" 854×480,
Ubuntu 20.04 stock (EmulationStation-first), the optional USB Wi-Fi/Bluetooth
dongle (present), a Linux gamepad, a mono speaker and stereo headphone jack, one
USB-A host; no touch, no HDMI. The internal memory can be wiped for a clean Linux
install.

**The flow.** In a game window (Twirl, Wheels) press **Play on Controller**: the
house builds a bundle of the game + its current scores, sends it to the paired
Controller, and the Controller opens it offline. On reconnect the Controller
uploads the scores it collected; the house merges them into the game's table.
The Controller lists the games it holds and can reopen them without the house.

**What exists.** Twirl is a canvas game in `public/js/manager/twirl.js` +
`templates/twirl.html.ep`; its top-5 table is a house setting (`app=twirl`) and
it is keyboard-only (arrows, Space, Esc, Enter, C). `Music.pl` already sends
audio to a linked machine (L/name/R rows) and video to another screen (TV boxes),
so a Controller is a natural output. `desktop/` is the Linux house app;
`jawnos-bt-daemon` is the BLE bridge.

**Decisions to make before code.**

1. **Controller shell.** A clean Ubuntu 24.04/Debian 12 image with WebKitGTK 4.1
   (the JawnOS desktop app fits) vs. the stock 20.04 (WebKitGTK 4.0, so the
   desktop app's embedded view needs a fallback) vs. a thin kiosk browser. A wipe
   is allowed.
2. **Node or thin receiver.** A full JawnOS node gives Music/Video outputs, peer
   sync and the app store for free; a thin game/music receiver is lighter on 2 GB
   but needs a new receiver protocol. Recommend the node first, with the game
   bundle offline so play does not depend on it.
3. **Standalone-first games.** Twirl is written for the manager's window/setting
   APIs. Extract the game into a self-contained bundle (HTML/JS/assets) with a
   storage adapter — house settings when online, IndexedDB/localStorage when
   offline — so the Controller runs the same code, not a fork. Wheels should be
   built this way from the start.
4. **Bundle contract.** Game id, game version, build hash, the score table, a
   bundle id, and the house's signature; the Controller verifies it before
   installing. Decide whether a bundle carries the whole game or a delta, and
   whether updates are pulled on Play, on reconnect, or both.
5. **Offline scores.** Per-run UUID, game version, initials/score, local time;
   merge on reconnect into the game's table (top-N per game/track; dedupe by run
   UUID; highest score wins, ties keep the earlier run; stamp `server_time` on the
   house). Decide what happens when the same initials exist on two Controllers.
6. **Music output.** Reuse the Music output rows; the Controller's own
   speaker/headphone jack is an output, and its Music panel can pick the house
   output (or itself). Store the choice per device. Decide whether a thin receiver
   can be an output without a full node.
7. **Wheels scope.** Wacky-kart game, controller-first: 2D/2.5D? tracks, AI,
   local split-screen or single-player? Are scores per track, per cup, or per
   session? Does it need the house data at all, or is the bundle a static game +
   score table?
8. **Controller identity.** A paired device with purpose `controller`, not a
   phone/desktop; it gets its own installed-games/scores rows and appears in
   Devices & networks. Its gamepad is read through the Gamepad API (Linux evdev)
   so the same code works in a browser, not a per-image keymapper.
9. **Transport.** LAN/Tailnet for the bundle and score sync; USB as an offline
   fallback (copy the bundle to the device). Decide whether the Controller pulls
   or the house pushes.

**Gate note.** A browser-only Controller dies if the house sets
`app_access=enforce`; the node/desktop path enrolls an app key. The offline game
bundle must not depend on the gate.

**First cut (if pursued).**

1. Add a Gamepad API layer to Twirl (D-pad/left stick → move/down/rotate; A →
   drop; Start/Select → pause/restart) so the Controller plays without a
   keymapper.
2. Extract Twirl's game loop into a standalone bundle with a storage adapter;
   keep the manager embedding it.
3. Add `GET /manager/controller/games` and a signed bundle download; a **Play on
   Controller** button in the game window.
4. A tiny Controller shell (kiosk browser or the desktop app) that lists bundles,
   runs them offline, stores scores in IndexedDB, and POSTs them back on
   reconnect.
5. Then Wheels, built standalone-first.

**File map.** `public/js/manager/twirl.js`, `templates/twirl.html.ep`,
`templates/start_menu/start_menu.html.ep`, `lib/JawnOS/Routes/manager_misc9.pm`
(the `/manager/twirl` and `/manager/controller` routes),
`templates/apps/controller.html.ep`, `scripts/gou_provision.pl`, `Music.pl`
(outputs/video), `desktop/` (shell), `scripts/app_release.pl` / `releases/`
(only if the Controller is an Android app; it is not, on the stock Ubuntu).

## T-Deck parity (from the watch)

The deck (`jt.ino`) now carries the watch's BLE transport: outbound notifies are
cut to the link's MTU (`ble_notify_payload`) and gated on the central's
subscription (`ble_link_ready` / `MyTxCallbacks`), a compressed bridge payload is
inflated (`ble_inflate_if_zlib`), and a button tap goes over BLE first
(`tap_over_ble`, wired into mb1..mb8) with queued taps flushed the same way - the
tap envelope is ~450 bytes and is no longer truncated to 20.

State and remaining work:
- **Voice clips on the deck (route A) are in.** A recording (`/recordings/
  <epoch>.wav`, 16 kHz mono) is folded to 8 kHz, compressed to IMA ADPCM (~8:1 on
  the deck: 128000 -> 16444 bytes, verified) and sent as one base64 `voice`
  message over the BLE bridge, which `subs::voice_ingest` funnels into the same
  transcription a tap reaches (`deck_voice_compress`/`deck_voice_ble_send`).
  **The link is in too, and needs no WiFi.** `subs::ble_adopt_scan` (a 30 s tick
  in `President.pl`) asks the bridge daemon to scan; the daemon now reports each
  device's advertised service uuids (`desktop/jawnos_desktop/ble.py`), and a
  scanned device whose advertisement carries the Nordic UART service, and whose
  address the tree does not already hold, is one of ours. The server connects to
  it, the board's own `state_request` (chip_id + purpose) is what records it
  (`ble_message_processor` -> `ble_device_record`), and the ordinary host rule
  bridges it - "plug it in and it is known", with no access point at all. A device
  that speaks NUS but is not ours is tried once and left alone for ten minutes.
  Verified end to end on 2026-10-16: the deck (`98:A3:16:CD:EC:8D`, chip
  `13495436`) was adopted by radio and linked.
- **A stale machine id no longer strands a device.** `manager_file_maker` builds
  an id as `<who>@<database>.<computer>`, so renaming the database (initial ->
  jawnos) retired every stored id: a device's record then named a machine no row
  held, `ble_homebase_alive` treated that phantom as alive forever, and the real
  homebase yielded its own device every 60 s - which is why this box never bridged
  the watch or the deck. `ble_machine_match` compares the parts that survive a
  rename (the person and the computer name), so the homebase recognizes its own
  device again; `ble_rehome_check` then rewrites the record to the current id. The
  deck re-homed itself to `Jonathan Ferwerda@jawnos.Laptop`. The anti-thrash in
  `ble_enforce_hosts` keeps a single link on the device it already holds, since the
  daemon bridges one radio at a time, and `ble_yield` now releases the link only
  when the device being yielded is the one actually linked (yielding the watch
  used to drop the deck, which then reconnected and cycled).
- **The deck's partition table is our own** (`jt/partitions.csv`, wired with
  `board_build.partitions`): two 6 MB OTA app slots and a 3.875 MB FFat, instead
  of the stock two 3 MB slots + 9.9 MB FFat. The sketch sat at 95% of 3 MB with
  the BLE transport, voice clips and UI already in, so there was no room for the
  wake-word stack still to come; it now sits at ~48% of 6 MB, with FFat still
  holding ~30 clips. Flashing the new table erased the FFat (config restored to
  defaults; the deck's BLE identity is the server's record, so it stayed known).
- Wake words run on the deck from `jt/voice_models.h` (`vad` and `hey_jawn`).
  `jawn_do` is trained and wired on the watch (`jw/jawn_do_model.h`,
  `jw/voice_models.h`), but the deck's `voice_words[]` has no row for it yet.
- The deck's **FFat was corrupt** (it mounted, listed no files, yet reported only
  part free, and every write failed); it now heals that at boot with a write
  probe and a reformat, which is what let recordings land again.
- The deck's blank screen was **the wrong firmware**: `pio run -t upload` with
  two boards on USB auto-picked the watch's port, so the deck was running `jw` and
  resetting in a loop on the LilyGoWatch S3 board assert. Flash with the port
  named - deck `--upload-port /dev/ttyACM0` (SER 98:A3:...), watch
  `/dev/ttyACM1` (64:E8:...) - and it boots the deck UI.

## Shopping / Market / warehouse

Done: `quantity` as a first-class budget — a stream **rate** from the appointment
`quantity` over the window, and a fixed form (`6quantity`) that reads the
warehouse on hand; `budget_autocalc` fixed to a rate (no more window-averaging);
the **Market** app (vendor + list dropdowns, a need/want dial per row, Enter adds,
a `Here:` list from the position and the vendor's home plate); named lists
prepopulated from the house categories; cart → **Checkout** writes a `purchase`
per line on the item's own app; a **barcode scan** resolves a code once (house
item, then a catalogue, then the model's naming) and makes a house item app; the
native **JawnScan** bridge; **packaging autofill** via the model; the
forgot-to-check-out reminder; and reading a whole **receipt** — the scanner (ADF
feeds a long one in one pass) or a photo → the vision model reads the lines → a
confirm panel names each in our terms and links it into the list in the cart.
A **Receipts** pane reopens what was kept — its page thumbnails open inline and
**Add to list** puts its lines back on the list in the cart; the scanner buttons
follow the host's feeds (a computer, not a server), and an ADF batch is read in
page order rather than modification-time order. A scan also shows its work live —
the scanner's own line (with `--progress`) and each page as it comes off the feeder
(scanimage writes a page only when it is complete, so the image pops in then) —
Cancel stops it mid-feed, and a run that produces nothing says why (no paper,
device busy). The confirm shows the page full size beside the lines, with the
date, total, paid-by and tender reference editable so they can be checked against
the paper; and a barcode scan can be
handed to another tab in the house (that tab opens its own Google scanner as if
it had pressed Scan, and the code comes back to the tab that asked; a browser
without one gets a live camera view), selected from the abilities list
(camera, scan, printer) the capability table now carries. A phone browsing its
own jawn is reached through the peer rail: the camera tabs of every enrolled
peer are gathered in parallel, and the chosen peer's own manager relays the scan
command to its tab. A scan run is a session: the machine that pressed Scan owns
it and remembers the device it used last (a phone chosen once is the default),
the phone re-opens its scanner for each read (rapid fire), and the reads collect
on a scanning page - Done puts them on the list, Cancel (or the phone's Back)
throws them away, and either ends the phone's sheet (a native stop broadcast,
since the WebView is paused behind it). The picker stays on the scanning page, so
a second input can join the same run and each can be stopped on its own. A
computer with a webcam reads with zbar on the server instead, real time. Displayed app names are run through
`format_name`; the unformatted name is only ever the key. Market also reopens the
list it was last on. Checkout fills an expense transaction from the cart without
writing anything yet; Save is what records the purchases and stock, after the
person has set each line's quantity and packaging (a + beside Unit names a new
one on the spot). An account app carries a
`payment_type` in its Configure panel (cash, debit, credit, visa, mastercard,
amex, interac, crypto, ...), and a receipt's printed tender is matched to it —
an exact word first, then its family when that family has a single account
(credit -> the only mastercard/visa, debit or interac -> the only debit card);
Checkout writes the purchases, then opens the list's category with an expense
transaction prefilled from the cart for a person to check and save. The
warehouse sweep also adds a shelf-short item the list does not hold yet (as a
need) and runs on a ten-minute Alarm timer, so a due item surfaces without the
Market window being opened. The vendor ↔ list links are an explicit, editable
**Shops at** section in Market; an edit updates the same learned links the
`Here:` lists and a vendor's place follow (job 00000152).

Still to do:
- **A real receipt through the ADF** — the paths are built, the live view and the
  page order are proven, but the feeder is currently answering `Device busy` (a
  failed pull leaves it needing a clear/reset); load a real receipt, press
  Receipt → Scan (ADF), and confirm a long one arrives as its pages in order.

- **Low-confidence lines** — landed 2026-12-27 (job 00000151): the confirm panel no longer just trusts the names. A line the house named from the receipt text (the batch/model fold, `matched_by` of `name`, not a barcode/known/list match) is highlighted with a `check name` badge, and included line prices are summed against the printed subtotal/total in a mismatch box; each flag clears as the person edits that line. Tax reconciliation stays in the tax delta box.
- **`market_cart_watcher`** — the forgot-to-check-out reminder (`Alarm.pl`) is
  written but never time-tested.
- **Native receipt capture** — the JawnScan bridge sends a barcode today; give it
  a photo path so a receipt can be captured on the phone as well as loaded.

## Platforms & multi-user — findings (2026-10-18)

The product is the **house**: a bundled app that runs the Perl tree and SQLite
on the device. The WebView is the house's own UI, not a separate client. "No
clients" means every supported platform needs a house app; the browser is a
fallback, not the product. The platform matrix itself is
`docs/platform-roadmap.md`; this section keeps the identity and tenancy half.

### Ports and hosting — moved

The native-port plan is `docs/platform-roadmap.md` (P0–P5, the platform seams, Windows native).
The stack alternative is `docs/migration-roadmap.md`, and the metal (KS-5, VPS,
tailnet, LXC/containers) is `docs/infrastructure-roadmap.md`. The 2026-10-18 findings that suggested
WSL2 or Cygwin/MSYS2 for Windows are superseded by platform-roadmap D4 (native, no WSL) and D9
(direct signed distribution); do not route a new task from them. Re-measure the seam from
platform-roadmap if the counts are needed again.

What remains this document's own is the **multi-user / identity / tenancy** design below, and the
one platform question platform-roadmap deliberately leaves open: **iOS**. iSH can run Perl, but iOS
suspends the app, so it is a foreground house, not an always-on one. A true iOS house is a Swift
local-first rewrite (same schema, native UI, background sync via the OS), not the Perl tree. Choose
one; do not call it a client.

### Multi-user readiness

**The vocabulary exists; the boundary does not.**

What is already in the tree:

- `$gb::social_constructs` (`perl/gb/02_labels_and_collectives.pl` 124) defines
  six dimensions — communities, teams, clubs, projects, accounts, people — each
  with a singular name, a default, and a picker order.
- `mailbox` carries all of them as columns (`database/schema.sql` 76);
  `appointments` carries project/club (line 22) and account (line 6);
  `warehouse` carries project/account. So **only mail is fully construct-keyed
  today**.
- *(2026-10-21)* The tuple grew to eleven — communities, clubs, teams, people,
  projects, institutions, governments, corporations, places, vendors, events —
  and `accounts` was retired as an address coordinate (its mail column stays
  for rows already filed under one). The mailbox reader, the list, delete, the
  websocket filer, the depublicizer and `/watch/chat_received` all derive the
  tuple from the hash now, and the People app grows a tab per kind on its own.
- *(2026-12-11)* The **Relational board** reads a wider list,
  `$gb::relational_constructs`, the social tuple plus `feelings` (`feel`) and
  `actions` (`action`), so a feeling the Health app files can be linked to an
  activity the house does. The **mailbox tuple stays** `$gb::social_constructs`:
  `mail_construct_columns()` must never grow a feeling or action column. The
  board's library, its drop groups and `relational_link()` use the wider list;
  the Guide's name resolver and the People chips keep reading the social one.
- `$gb::master_plan` (`perl/gb/07_master_plan.pl` 8) is a code-resident
  containment tree (team → clubs → communities → projects). It is read by one
  template, the ticket-request team dropdown
  (`templates/store/ticket_request_privilege.html.ep`); it is not stored,
  editable, or linked to any row.
- `$gb::chairs` (`perl/gb/01_state_and_defaults.pl` 154) is the only role hash:
  guest/resident/citizen/blacklisted with ranks 0-3. Routes enforce it ad hoc
  with `if $c->session('privilege') eq 'citizen'`.
- `tickets` are session grants; `paired_devices` and `device_requests` are
  device identities with challenge/response login. A paired device is minted
  `citizen` (`device_store_pubkey`) and gets the same `me` settings as everyone
  else. `tickets.name` is a display label, not a principal.
- Mail **public channels** (`/manager/mail/public_channel`, `mail_channel_key`)
  are the one existing sharing primitive: a citizen advertises one construct
  tuple to guests. It is mail-only and guest-only.
- One key: `house_key`/`suds_grabber`/`session_suds` give every session and
  every peer the same data key. Per-note encryption already takes a secret
  (`note_encrypter($secret, ...)`), which is the seam a per-construct key needs.
- Peer sync replicates every table with a `server_time` except a small forbidden
  list (`sync_table_list`). Every peer is fully trusted and holds the key.

What is missing for the team/community model:

- **A person principal.** No `users` table; every session is the same citizen.
  A person is already an app whose `pos` or `mab` setting is `person`, so do not
  add a parallel people table: use the person app as the principal. The app's
  `uuid` setting is per-device (settings rows are keyed by `device`), so use the
  app name as the house-wide identity, or add one canonical `person_id` record
  and keep names/`aka` as aliases across rename-merge. Carry that id on tickets
  and paired devices, and read `me` settings per person (or person+device).
- **A persisted construct registry.** Constructs are already apps
  (`pos`/`mab` = community, team, club, project, account, person); what is
  missing is the hierarchy and the memberships. Add a small
  `construct_links`/`construct_members` pair keyed by the app (name, with `aka`
  aliases), and derive the tree from `$gb::master_plan` at migration time. Do not
  duplicate the app rows into a second noun table.
- **Membership and roles.** A `construct_members` table
  (`construct, person_id, role`) with explicit verbs (owner/manager/member/
  viewer/guest). This is the `$gb::roles` that does not exist yet.
- **One authorization gate.** A single `can($principal, $verb, $row)` helper that
  every route calls. The current spread of ad-hoc privilege checks is the main
  correctness risk; adding a scope column without one gate will leak.
- **Construct scope on data.** Appointments and warehouse need a narrowest-scope
  column (or the missing construct columns), with ancestor resolution for reads.
  Keep the existing columns for the mail picker during migration.
- **A key decision.** "No clients" forces the thick path: shared data is
  replicated to member houses, so per-construct keys are required and each house
  enforces `can()` against a signed roster. The only real choice is whether
  member houses are trusted to enforce it, or the roster arrives as signed deltas
  so a house cannot grant itself a role.
- **Scoped sync.** Full-table replication is correct for one person's devices and
  wrong for shared constructs across houses. Construct-scoped sync is a later,
  separate project.
- **UX**: a share gesture, a team view, a role admin panel, and a visible "who am
  I" (today the UI has one `me`).

Naming note: there is no `$gb::roles` in the tree today. If that name is meant to
hold the per-construct role matrix, create it as such; do not overload
`$gb::chairs`, which is only a rank.

Rough readiness: construct vocabulary ~60%; identity, authorization, keying and
sharing ~15%. This is a design-and-implementation project, not a configuration
change.

### Deployment model (from the discussion)

This is the working model. Containers and the host are `docs/infrastructure-roadmap.md`; what follows
is the tenancy model, not the metal.

- **House** = one person's machines, which is what the mesh already is:
  `signatorial` + `remote_machines` + the sync group. Give the house one owner
  person and one house keypair; its machines are peers.
- **Community** = the umbrella/host: the machine(s) that run club containers,
  keep the directory of clubs, and issue/verify tickets. A community of one club
  is still a community.
- **Club** = the business/tenant: its own server/container, database,
  `.house.key`, signatorial identity, port block (`PORT_AHOY`..`PORT_COMS`) and
  `~/.president`. Several clubs can live on one community host, one container
  each; the host owns TLS/reverse proxy, backups, monitoring and port allocation.
- **Team / project** = a construct *inside* the tenant container (the club, or
  the top-level `team` per `master_plan`), not its own container at first. Scope
  rows, not processes. A team becomes its own container only if it is a separate
  trust/legal tenant; otherwise per-team containers force cross-container
  federation before the ACL exists.
- **Admission** = the club's governing role issues a signed ticket to a house.
  The ticket binds club/team, house pubkey/signatorial, person id, construct id,
  role, expiry and issuer; **any house verifies it offline**, and the community
  host records the issuance and publishes revocations as signed deltas. The
  substrate is already here: `signatorial`, `remote_machines.pubkey`,
  `peer_sign_request`/`peer_verify`, `paired_devices` challenge/response, and the
  `tickets` table. Extend the ticket rather than invent a new PKI.
- **No clients** = every device runs a house app; there is no thin browser
  client. The app bundles the tree, the database and the UI (a WebView to
  localhost), and the house is a peer of the club/community containers.
- **Data placement** = personal data stays in the house; shared club/team data
  is **replicated to member houses** (thick), because a house must work offline
  and cannot ask a server to render a view. That makes per-construct keys and
  scoped sync mandatory, not optional, and every house enforces `can()` locally.

A shared family/work computer is the same decision at a smaller scale: run one
house container per person, or one house with multiple people. Do not build
per-appointment visibility for a shared DB; if a household genuinely shares data,
treat the household as a small club/tenant with members and roles.

### Identity, UUIDs, and the active context (from the discussion)

**One person id, minted once.** A person is already an app (`pos`/`mab` =
person), but the app's `uuid` setting is per-device. Mint one canonical
`person_id` per person, store it on a small `people`/construct record, and keep
the app name + `aka` as aliases. That id is what a ticket, a membership row and
a record's `person` column carry. A person may be in several clubs/teams; the
same id is used everywhere. A house is admitted separately (`house_uuid` +
keypair), so a person can have a personal house and a work house, both bound to
the same person id.

**People column vs membership table.** Keep both, for different jobs:

- `appointments.person` (and `mailbox.person` where it already exists) says who
  the record belongs to or who acted. A record shared by several people needs a
  `record_people` join table (or a JSON list for a first cut).
- `construct_members(construct, person_id, role, since, until)` is the roster and
  the authority. Trust comes from this table plus the ticket, not from a people
  list on the record.
- Every write also records `construct`, `actor_person`, `actor_role` and the
  issuing ticket in the audit.

**Stabilize the app identity value, not the row uuid.** There are two uuids:

- `settings.setting = 'uuid'`, `value = <uuid>` is the **app identity**; it is
  what `sc_*` arrays and `settings_grabber({ uuid => ... })` reference. This is
  the value to make one-per-app across every machine.
- `settings.uuid` is the **row handle** used by sync/merge. Leave it random; it
  is a finder key, not an identity.

So the migration is much smaller than rewriting every row:

1. Pick one canonical app identity per app (the oldest/server copy), update the
   `uuid` setting on every device to that value, and rewrite every reference:
   `sc_*` JSON arrays, any stored `cx_uuid`/construct value, and derived caches
   (`relational` buckets/bubbles). `aka` holds names, not uuids; `nfc` holds
   appointment/file uuids, not app identities, so check them but do not rewrite
   them blindly.
2. Stop minting divergent identities. `settings_grabber` currently creates a
   `uuid` setting when the current device lacks one; it should first look for
   the app's identity **on any device** and reuse it, minting only when none
   exists. `setting_initializer` should do the same.
3. Use the app's `unique` flag (Configure -> appointment list: visible/unique/
   permanent) as the per-device signal. `unique = checked` means the app's
   settings are device-local (the restart commands on a phone vs a computer),
   and `merge_table_rows` already refuses to take them from a peer. Keep those
   rows per-device; do not force one shared value. `@gb::protected` and the
   sync-excluded settings (`open_tabs`, `scrollTop`, `jopen`, `dimensions`) are
   the other device-local cases.
   **Caveat:** `merge_table_rows` skips **all** settings for a `unique` app,
   including the `uuid` row. Make the identity row (and `pos`/`mab`/name/`aka`)
   an exception that always merges; only the app's operational settings stay
   device-local, or `unique` apps such as "restart" keep divergent identities.
4. Verify: one app identity per app, every `sc_*` reference resolves, no two
   devices hold different identities for the same app, and a `unique` app still
   has its per-device values. Row uuids stay as they are; the merge path changes
   only to let the identity row through.

**Active context (keyboard and writes).** The keyboard's `#accounts` and
`#projects` are viewer filters; they are not an authority. Add one explicit
scope, per browser tab: `Community > Club > Team > Project`, with Account and
Person as attachments. Show it as a breadcrumb above the keyboard with
`Home`/`All`; "All" means all within the active scope, never all in the
database. A write sends the narrowest construct (plus its ancestors) and the
actor; the house checks membership and role against its signed roster, stamps
the record, and rejects a scope the person is not in. When no scope is chosen,
say **Personal** explicitly. Switching a crumb or Home changes the scope for new
appointments and refreshes the open views; it does not rewrite existing records.

**Club as the tenant.** This is the clean reading of the discussion:

- Community = the host/umbrella; Club = the business unit, and the container is
  set up for its teams/projects/accounts/people. If the top-level `team` in
  `master_plan` is the actual business, the container boundary follows that
  level instead; confirm the mapping.
- If a club is a business, a member is in at least one team below it; roles are
  per membership and inherit downward, never upward.
- `$gb::master_plan` is the authority. The earlier "inverted" note is
  withdrawn: take its nesting as the hierarchy and map the words onto it (the
  top-level `team` nodes are the governing layer; `clubs`, `communities` and
  `projects` nest below). `$gb::social_constructs` order is only the picker's
  display order, not the hierarchy.
- Per-team/project containers are only for separate trust/legal tenants; the
  normal case is scope rows inside the club container.

### Hosting strategy

The per-platform hosting plan is `docs/platform-roadmap.md`; the containers and metal are
`docs/infrastructure-roadmap.md`. This document keeps no second copy. The iOS decision above is the
one platform choice those roadmaps do not own.

### Hardware classes (manufacturing)

Four device classes, matching the mesh's existing shapes:

- **Embedded** — ESP32 / Pico 2 W firmware (`jp/`, `jt/`, `jw/`). It is not a
  house host; it advertises `_jawnos._tcp` / BLE and is driven by a house. This
  is the easiest to brand: use a pre-certified module, design the carrier board
  and enclosure, and keep the module's antenna and grant conditions. Say
  "Powered by ESP32/RP2350" under the vendor's brand rules; you cannot call the
  chip your own.
- **Mobile** — the house app on Android. The clean path is AOSP without GMS,
  your app preinstalled as a system app, and your own OTA; that sits outside the
  Play/sideload verification path. A GMS-certified phone pulls you into Google's
  OEM terms. Voice telephony needs carrier certification (PTCRB/GCF, VoLTE,
  E911); a Wi-Fi/data-only handheld avoids most of it. Designing a phone from
  scratch is an ODM business, not a first product.
- **Computer** — a mini-PC/SBC appliance: buy components, integrate, install
  the house image, brand and warrant it. This is the natural first hardware
  product and the physical form of "no clients."
- **Server** — the same appliance with ECC/RAID/rack options and LXC per
  club/community. Start as a software SKU on the computer, not a separate board.

Order: computer/server appliance -> embedded carrier boards -> mobile via ODM.
Do not do all four at once.

Compliance is the real gate, not assembly:

- A pre-certified radio module simplifies FCC/ISED/CE-RED, but the final product
  still needs EMC/safety testing and the module's integration/label conditions;
  budget a test house per product and region.
- Branding the final product makes you the manufacturer of record for
  compliance, warranty and liability, even when a contract manufacturer builds
  it. Product liability insurance and an RMA/spares plan are part of the
  product.
- Android without GMS means no Play/FCM; the house already speaks WebSockets,
  but background delivery on a phone is an OS problem, not an app one.
- Batteries add UN38.3/IEC 62133; laptops add thermal/safety work; phones add
  carrier certification. Start with mains-powered, fanless appliances.
- Ship review includes GPL/firmware licences and privacy (the house holds
  personal data), and secure boot / signed OTA for every shipped board.

The software already has the shape: `@device_types` is the three house hosts
(mobile/computer/server), and embedded is the fourth mesh class (`jw`/`jt`/`jp`),
which does not run the Perl tree. Add `embedded` to inventory/capability
reporting, not blindly to the manager's `@device_types` loops.

### Recommended minimum shape (one club, several houses)

1. **Person = principal.** The person app is the principal; a ticket or paired
   device names it. Keep one canonical id per person (reused across houses),
   with names/`aka` as aliases.
2. **Constructs stay apps; hierarchy and membership are rows**: one table for the
   hierarchy, one for membership, roles as verbs.
3. **One gate**: every read/write resolves a row's narrowest construct upward and
   asks `can(...)`. No route compares `privilege` directly.
4. **Scope data by the narrowest construct**; a team view is a query, not a
   separate database.
5. **Thick is forced by "no clients."** Shared data is replicated to member
   houses, so per-construct keys and scoped sync are required; each house
   enforces `can()` locally against a signed membership graph.
6. **Notifications target a construct + role**, not the global `citizen` role
   (`notification_sender` already takes a `role` key).

Do **not** fork a Perl tree or a SQLite database per team: cross-team views,
shared people, and the audit/recovery tools all assume one database. Scope rows,
not processes.

### Phases (rough, one developer)

- **P0 — identity + identity pre-flight (2-3 weeks).** Mint one canonical
  person id per person; give each house a `house_uuid`; audit the app identity
  values, duplicate app identities and `sc_*` references; use the app `unique`
  flag to mark device-local settings. No writes yet. The read-only audit is
  `scripts/multiuser_p0_audit.pl` (`--db`, `--json`, pinned by
  `t/2391-multiuser-p0-audit.t`); the 2027-01-02 findings are in
  `docs/multiuser-p0.md` (job `00000154`).
- **P1 — app identity + membership (3-4 weeks).** Canonicalize the app identity
  value (not row uuids), rewrite `sc_*`/stored references, fix the mint path;
  add `construct_members`; take `master_plan` as the hierarchy; write `can()`.
- **P2 — admission + context (2-3 weeks).** Extend `tickets`/`remote_machines`
  with house/person/construct/role/issuer/signature; make tickets verifiable
  offline; add the scope bar and house-stamped writes.
- **P3 — scoped shared data + keys (4-6 weeks).** Appointments/warehouse scope in
  each house; route-by-route adoption of `can()`; team views; share control;
  construct notifications; audit entries; per-construct keys and scoped sync so
  a replicated club DB is readable only by its members. The bulk of the work.
- **P4 — more containers / cross-club federation (months).** Per-team
  containers and cross-club sharing. Only if a trust/legal boundary demands it.

### Decisions needed before code

Recorded 2027-01-01 (job 00000155) after walking each question against the tree.
Each answer is grounded in what the tree does today; where it is only the
section's recommendation or needs the owner's word, that is marked.

1. **Tenancy boundary — chosen: the club.** The container is the `clubs` entry
   inside a top-level `team` in `$gb::master_plan` (`perl/gb/07_master_plan.pl`
   8: top-level `team` -> `clubs` -> `communities` -> `projects`), because the
   master plan nests the business units as clubs under the top-level teams and
   the section already says a team becomes its own container only for a
   separate trust/legal tenant. The top-level `team` is the community umbrella;
   teams and projects are construct rows inside the club container. *Owner
   confirmation needed: confirm the master_plan word mapping (top-level `team`
   = community, its `clubs` entries = the business tenants).*
2. **App identity — chosen: yes, one identity per app across every device,**
   **even for an app with `unique` checked.** `settings.setting = 'uuid'` is what
   `sc_*` arrays and `settings_grabber({ uuid => ... })` resolve
   (`lib/JawnOS/Domain/Name.pm` 879-880, 1564-1565), while `settings_grabber`
   mints a fresh random `uuid` when the current device lacks one (Name.pm
   1652-1656); `merge_table_rows` skips all settings for a `unique` app today.
   `unique` governs the app's operational settings (device-local values); the
   identity row (plus `pos`/`mab`/name/`aka`) must always merge. *Owner
   confirmation needed (the section's recommendation is yes).*
3. **Canonical copy — chosen: the copy the house already references wins;**
   **tie-break the oldest settings row, then the lexically smallest uuid.**
   Today sync merge is newer-wins on `server_time` with table-specific special
   cases (`lib/JawnOS/Manager/Part17.pm` 99 onward), and no rule counts inbound
   `sc_*`/`uuid` lookups. Pick the value the other machines' `sc_*` arrays and
   `settings_grabber({ uuid => ... })` references already point at so the
   migration rewrites the fewest rows, and rewrite the losing side's references
   in the same pass; the deterministic tie-break keeps two empty-reference
   clones from picking differently on each device. *Owner confirmation needed.*
4. **Person id — chosen: one id minted once per person, reused across every**
   **club/team, with the house bound separately.** A person is already an app
   (`pos`/`mab` = person) whose app `uuid` setting is per-device, so the
   canonical `person_id` must come from one dedicated record reused across
   houses; a house gets its own `house_uuid` + keypair (the tree already has a
   `house_uuid` setting used by the crest/publication path, `lib/JawnOS/Manager/
   Part20.pm` 553-558, and `Part21.pm` 211, but not yet for admission). This lets
   a person hold a personal and a work house under the same id. *Owner
   confirmation needed (recommendation is yes).*
5. **Trust — chosen: membership rosters arrive as signed deltas, with**
   **per-construct keys, and each house enforces `can()` locally against the**
   **signed roster.** Every peer is fully trusted and holds the one `house_key`
   today (peer sync replicates every table with `server_time` except the
   forbidden list), and `remote_machines.pubkey` / `peer_verify` and
   `paired_devices` challenge/response already give the signed substrate. A
   member house holding a replicated club copy could grant itself a role if it
   were the sole authority, so the signed delta is the authority and the local
   `can()` check is enforcement. *Owner confirmation needed: this chooses the
   stricter option.*
6. **Shared device — chosen: containers (one house container per person);**
   **a household that genuinely shares data is a small club/tenant with members**
   **and roles.** Each machine already has its own `~/jawnos` tree and
   `database/jawnos.db` (AGENTS.md) and the deployment model already runs a
   club per container; this avoids building per-appointment visibility for a
   shared database, and the club/tenant model gives shared household data the
   same ACLs. *Owner confirmation needed.*
7. **iOS — chosen: foreground iSH house first; the native Swift local-first**
   **house is deferred.** iSH runs the same Perl tree and schema with no rewrite
   (`docs/platform-roadmap.md` notes macOS is dropped and this document keeps
   the iOS question); iOS suspends the app, so it is a foreground house and
   never an always-on one, which matches a phone. It is a house, not a client,
   and is revisited only if the Perl tree proves impractical on iSH. *Owner
   confirmation needed (this chooses one of the two options the section names).*
8. **Windows — chosen: pure native Windows via `platform-roadmap` D4/D10**
   **(signed per-user `Setup.exe`, no WSL/Docker; D9 direct distribution), and**
   **the shipping order is Linux + Android now, Windows next (P3 in progress),**
   **then iOS via iSH; macOS stays dropped (D3/D10).** This is the accepted
   platform-roadmap decision and the Windows installer is already built and
   live-verified on VM200; Android ships today as the mobile house. *Owner
   confirmation needed only for the iOS-after-Windows ordering.*

## Coding nightly (06:00)

The agent that works the JawnOS notes overnight. The operational detail is in
[`qa/README.md`](../qa/README.md) ("Coding nightly"); this is the plan and the
state it is in. Handoff note written 2026-11-02 03:45.

**Where it is**
- 05:00 QA suite, 05:30 UX loop, 06:00 coding nightly (on the machine chosen in
  Configure -> QA), Sunday 03:00 image + APK build. Times are editable in that
  card; Run now is there too, and the machine picker has **Off** to stop all
  three nightly timers on every machine.
- 06:00: reads the open JawnOS notes (`__president/qa_note_limit`, 1-25) newest
  first, makes a worktree and branch from `origin/working`, picks the repo or
  app lane, runs the coding agent there (read/grep tool turns), gates on the
  suite (`l0,l1`, plus `l2,l3` when the change touches templates, JS or routes),
  and on a red suite gives the same worktree back to the agent with the failing
  lines for up to two repair turns before the night counts as red. A green night
  bumps, commits and pushes the branch, then queues it with
  `scripts/land_enqueue.pl --trunk working --wait`; it never merges or pushes
  `main` and never restarts the house. It marks the note completed and files a
  Handbook report.
- Safety: a `nightly-pre-<stamp>` tag, `rollback.sh` in every run, automatic
  rollback after a post-merge failure, an APK/manifest backup before publish, a
  failure note filed as JawnOS/open, and `qa/coding_night/recover.pl` for a
  paste.

**Landed**
- 2026-11-02: the budget-light note was the first one completed by the nightly
  (v0.1.1810), and the fix did not work. The agent's `grep` pattern was an
  invalid regex, the tool reported 0 hits, and the model re-defined
  `budgetLight` inside the lazy budget chunk. The duplicate was dead code, and
  an appointment view never loaded that chunk at all.
- 2026-11-02 (v0.1.1811): the light is core
  (`public/js/manager/budget_light.js`); an invalid grep pattern falls back to
  a literal match; `t/63-js-parts.t` refuses a top-level function declared
  twice across the bundle; l3 clicks the light in WebKitGTK and fails when the
  click reaches nothing.
- 2026-11-02: repair turns and the prompt rules landed. A red suite is retried
  in the same worktree with the failing test names and a 4 KB tail of the log
  (default 2 attempts, `--repair-attempts` 0..3); the run records
  `repair_attempts`/`repair_exits`/`repair_suite_exits` and the reports print a
  `repairs:` line. The system prompt now names the `[[js-split]]` manifest,
  the `# tests-for:` header and t/93 map, the lazy-app maps, and one behaviour
  change = one test.
- 2026-11-02: the app lane repairs too - a red Gradle build goes back to the
  agent with its compiler errors and a bounded log tail before the note is
  failed. Configure -> Plat -> QA's machine picker also has **Off**
  (`qa_nightly_device=none`), which stops the suite, UX and coding timers on
  every machine while keeping the saved times; install, Save times and Run now
  are refused with the off message, and `qa/device_target.pl` honours Off even
  on a machine with no identity file. A house-wide settings row (`device =
  'all'`, which includes this choice) now moves the durable sync digest, so a
  choice saved on the phone reaches the table on its next sync instead of
  waiting for unrelated activity.
- The **index generator** landed: `perl scripts/agent_help.pl --write-index`
  rewrites `qa/coding_night/agent-index.md`, the nightly loads it, and `t/97`
  pins it to the tree.

**Next (in order)**
1. **First app-lane run.** The keyboard note (status/navigation bars -> IME
   gap) is still open; the app repo is on table and `gh` is authenticated.
2. **Notes sync.** The nightly reads each device's own database; confirm the
   JawnOS notes sync across laptop and table before relying on table's 06:00
   queue.
3. **QEMU image.** Rebuild on table when convenient (the artefact is 0.1.1739
   against the current tree); l5 reports `version_match=no`.

**Caution**
- The nightly pushes and restarts the live tree; a failed rollback restart is
  the one case a person must handle (`ROLLBACK RESTART FAILED`).
- A green suite is not proof of a UI claim. l3 now proves the budget light's
  core handler in Qt WebEngine (`qa/ui/webkit_probe.py`); any other UI note
  still needs its own probe, and a UI change the layer cannot exercise is
  unverified, not done.

## Cross-cutting

- **Help** — update each app's topic in the same commit as its UI, then
  `perl scripts/help_audit.pl`; the audit runs on push (`.githooks/pre-push`).
- **Version & restart discipline** — bump `./VERSION`, commit `v<version> - …`,
  push, then `perl scripts/restart.pl --reason "v<version> - …"` and read the
  verdict (0 accepted, 1 refused). Never write the status file by hand.
- **Selftest/home-away** — the phone gets stuck (timeline won't move) until the app
  is fully exited and reopened; investigate the websocket/reconnect path.
- **Access-denied errors** on laptop and phone (from an earlier session) — believed
  fixed with the session/secret pinning; re-verify if seen again.

---

### Quick file map for the phone/chat/mail work

- Routes: `lib/JawnOS/Routes/manager_phone.pm`, `manager_misc10.pm` — `/manager/phone`,
  `/manager/phone/sync`, `/manager/phone/call`, `/manager/chat`, `/manager/email`,
  `/manager/pen`; `mail_checker` is `Manager/Part25.pm`, `ticket_request_known`
  is `Manager/Part12.pm`, `email_receiver` is `Domain/People.pm`, and
  `phone_directory`/`phone_names` are in `Manager/Part12.pm`.
- Shared helpers: `lib/JawnOS/Domain/Web.pm` — `contact_normalizer`,
  `contact_matches`, `contact_apps`, `contact_lines`, `contact_line_label`,
  `phone_number_app`; `Domain/Embedded2.pm` — `merge_setting_values`,
  `name_change_pairs`/`_apply`.
- Templates: `templates/apps/phone.html.ep`, `templates/apps/chat.html.ep`,
  `templates/apps/pen.html.ep`, `templates/mail/conversation.html.ep`,
  `templates/mail/mailbox.html.ep`, `templates/configure/appointment_list.html.ep`,
  `templates/appointment_wrapper.html.ep`.
- JS: `public/js/manager/phone.js`, `public/js/manager/chat.js`,
  `public/js/manager/pen.js`, `public/js/manager/configure.js`,
  `public/js/mailbox.js`.
- App release: `scripts/app_build.pl`, `scripts/app_release.pl`, `scripts/app_publish.pl`;
  app `android/` in this tree (old GPL-3 releases: `~/jawnos-app/termux-app`).
- Probes/scratch: `.shots/` (gitignored), ticket in `.shots/ticket.txt`.
- Ringtone: `phone_ringtone` (`lib/JawnOS/Manager/Part12.pm`) and the app's `JawnRinger`.
- MMS: `subs::mms_list_check` (`lib/JawnOS/Domain/Sync.pm`),
  `Manager::mms_attachment_store` (`lib/JawnOS/Manager/Part31.pm`), the `mms`
  job in `perl/gb/01_state_and_defaults.pl`, and the app's `DeviceService.mmsList`.

### Quick file map for the shopping / market / receipt work

- Routes: `lib/JawnOS/Routes/manager_market.pm`, `manager_market2.pm` —
  `/manager/market`, `/manager/market/item_add`, `/item_kind`, `/item_delete`,
  `/item_flag`, `/cancel`, `/checkout`, `/scan`, `/receipt`, `/receipt/apply`,
  `/need`, `/refresh`.
- Shared helpers: `lib/JawnOS/Manager/Part05.pm` and `Part06.pm` — `market_list`,
  `market_lists_*`, `market_item_due`, `market_upgrade_need`, `market_sweep_needs`,
  `market_barcode_*`, `market_receipt_*` (read/name-batch/lines/scan/store/file);
  `scanner_scan_command` is `Manager/Part02.pm`; `Domain/Web.pm` —
  `warehouse_on_hand`, `warehouse_restock_for`; `warehouse_money_mirror` is
  `Manager/Part07.pm`.
- Templates/JS: `templates/market/market.html.ep`, `public/js/manager/market.js`;
  the budget picker `templates/configure/budget_goals.html.ep`.
- Each machine lists its own scanners in `config.json` (`scanners`); the office
  scanner is configured on the machine it is attached to, and may offer `ADF` and
  `Flatbed`.
- The live receipt test used scratch probes under `.shots/` that are no longer
  kept; `.shots/` is gitignored scratch.
- Snapshot recovery for a bad write: `subs::records_backup_decrypt` unseals
  `database/backups/jawnos_<ms>.enc`; **beware `subs::vacuum($app)`** —
  `delete_app` runs it and it wipes *all* of an app's settings when the app has no
  appointments and is not `permanent`.

## Operating system backbones

The aim is for JawnOS to be what a machine boots into, not only the desk on top
of a distro. mkosi builds the image; nothing here needs Yocto.

**Status (2026-12-08):** the install-to-disk image is built (VM103 boots it; `docs/roadmap.md`
Step 3). The A/B root and signed-update work below is **not this season**; `docs/roadmap.md` keeps
that decision. This section is the OS-image design, not a second season plan.

- **mkosi, Arch first, Debian second.** Arch is the small, current base the
  house's packages track; Debian follows as the conservative build for machines
  that must sit still.
- **Live USB with a `jawnos-state` partition.** The stick boots read-only and
  keeps the house on its own labelled partition, so a reboot keeps settings,
  data and the sealed vault instead of starting over.
- **Install to disk carries that state.** The installer copies the running
  system and adopts the same `jawnos-state` partition (or creates one), so a
  person can try the live USB and then keep exactly what they tried.
- **Updates: A/B root, dm-verity, systemd-sysupdate.** The root is read-only and
  verified; an update writes the spare slot, verifies it and switches on reboot,
  with the previous slot left for rollback. `jawnos-state` is untouched.

**Yocto is explicitly out of scope now.** It is recorded only for a future
sealed Linux appliance, where a one-purpose image and its BSP are the product;
Buildroot is its lighter sibling for the same job. Neither is a desktop path,
and pulling either in now would duplicate what mkosi already builds.

**TempleOS is a VM curiosity, not a backbone.** Its DolDoc-style live documents
are the idea behind Help's live fields and runnable examples (see
[`docs/help-livedocs.md`](help-livedocs.md)); the OS itself is kept as something
to boot in a VM and read, never as a base for JawnOS.
