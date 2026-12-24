# Inviting a customer to the remote screen

A customer who has **no JawnOS of their own** can still share their screen with
an operator's House for one session. They run only the standalone agent
(`remote-agent`); they never install JawnOS. This page is the operator-side and
customer-side runbook: how the invite works, what the launcher does, and how the
agent-only installer is built and signed.

The transport itself (the switch room, the WebRTC data channel, the DIVM frame)
is described in `docs/remote-desktop-protocol.md` and `remote/agent/TRANSPORT.md`.
This page is only the front door.

## Customer-initiated remote help (v0.1.4310; consent ordering v0.1.4343/4347)

The installed app has its own front door for a customer who is calling for
help. It never asks for a House address. The **JawnOS Remote Help** Start-menu
entry runs `remote-agent.exe --help`:

1. The app asks the public switch for a code: `POST /v1/remote/help` on
   `https://thejunderground.com`. The mint is anonymous and rate-limited, the
   code lives five minutes, and it works once. The reply also carries the
   waiting room, the complete agent socket and its one-use `agent_pass`.
2. It shows the eight-character code large, with **Cancel**, and the warning:
   *Read this code to the person helping you. Only give it to someone you
   called.*
3. It joins the waiting room as the agent with that pass, using the exact
   `agent_ws` the switch returned. A transient 404 or network failure keeps the
   code window up and retries every two seconds while the code lives; a 410
   means the code is gone. Cancel works during that wait. The switch's help join
   was fixed on 2026-12-03, so a valid room now joins.
4. The operator enters the code in the `test` appointment's **Connect →
   Remote access → Connect to a customer** (or the Remote screen's field); the
   House signs the redeem and joins as the viewer.
   The switch's room `join`/`hello` frame carries the House `name`; the app
   uses it (falling back to the House handle) in the question.
5. The customer sees **Allow remote control from <House name>?** with the
   literal **Allow remote control** button and **Deny**. The app answers the
   viewer's offer and opens the data channel, then immediately sends
   `{"type":"consent","state":"pending"}` so the House viewer shows
   *Waiting for the customer to allow…*. It holds the contract `hello` until
   the customer allows: the viewer goes **Live** and starts its `test` desktop
   row on that `hello`, so both wait for consent. Nothing is captured and no
   input is applied before Allow; an early `welcome` only remembers what to
   start, and input batches are dropped. After Allow the app sends the held
   `hello`, the viewer's `welcome` starts capture and input, and the
   always-on-top indicator with **Stop** remains. Deny, Stop, Cancel or a
   closed window sends `stop`/`bye` and exits, sharing nothing.
6. Each launch mints a new code; there is no persistent access. If the room
   socket drops before the data channel, the agent grant is spent: the app says
   the code can only be used once and exits, and the customer opens the app
   again for a new code.

> **Live switch (2026-12-03).** The switch's help join was fixed:
> `Help.consume_agent` now normalizes the grant's `handle/room` to the stored
> slug, and the live WebSocket join returns the room hello. The app's
> two-second retry remains for a transient 404 or network failure. This was a
> switch-side fix; the agent retry is the fallback.

`--help` is the help mode. `--usage` (or `-h`) prints the flag list. A plain
`remote-agent.exe` launched with no arguments on Windows and without a session
token in its filename also opens help, so the Start-menu entry can name the exe
directly. The per-token `JawnOS-Remote-Agent-<token>.exe` still fetches its own
session (`GET /v1/remote/session?t=…`) and the launcher/invite path below is
unchanged. The app calls only the switch: no House address, no house API.

### Known limits and verification (2026-12-03)

- The switch closes an idle room socket after 120 s. The data channel can
  outlive it, but the 2026-12-03 e2e saw one help run end at that boundary and
  the viewer's keepalive did not prevent it in one run. Long help sessions need
  the room/keepalive fix.
- Verified in a real Qt WebEngine Browse window (PySide6 6.11.2): before Allow
  the viewer showed *Waiting for the customer to allow…* with no picture and no
  `test` start row; Allow produced Live/frames/input and the `test` row started
  only after Allow; the stale *The agent stopped answering.* cleared on resume;
  Stop closed the row; a second launch used a new code and the spent code
  returned `not_found`. The main `jawnos-desktop` shell was not navigated (it
  restarted when pointed at the dev House), so a main-shell re-run remains.
- The Allow prompt shows the House display name. Set a friendly House name for
  customers (the dev House currently shows `Dev`).

## The short story

1. The operator opens **Remote screen** and presses **Start on the switch**.
   The House mints a switch room and a one-use pass, joins as the House
   participant, and also mints a **short invite code** (eight letters and
   digits) shown at the top of the card. (The appointment Connect group's
   **Remote access** panel is the other front door; see *The Remote access
   panel and the session token* below.)
2. The operator gives the customer two things: the **House address** and the
   **invite code**. **Copy code** puts the code on the clipboard and **Read
   aloud** spells it out a character at a time for a phone call.
3. The customer opens **JawnOS Remote Agent** from the Start menu, types the
   House address and the code, and approves the agent's own consent window. The
   launcher fetches the room and pass from the House and starts the agent.
4. The invite code is spent the moment it is redeemed. The room and the House
   grant live two hours; the agent's pass and its invite code live for the
   operator's chosen pass lifetime (one minute to two hours, default 15
   minutes). The pass is accepted directly at the room socket, where it is
   never spent, but the House revokes it at the switch as soon as the agent's
   contract hello arrives (and again on Stop), so a leaked pass stops working
   then. The switch closes the agent's signaling socket; the agent keeps the
   data channel. A new **Start** (or **Generate code** on the panel) issues a
   new room, pass and code.

## The invite route (`GET /invite/<code>`)

`lib/JawnOS/Controller/manager_misc2.pm`

- `action_9305` is the public route. It is the **only** new public surface; every
  other remote route stays behind the human Gate.
- It is exempted from the app gate (`lib/JawnOS/Manager/Part30.pm`,
  `app_public_path`) and the login gate (`perl/hooks.pl`), the same way the box
  office and the passkey doors are, because the customer has no session. The
  code is the whole credential, and the route checks it itself.
- `remote_invite_create` (called from `action_9302` after the House joins) mints
  an eight-character code from `[A-Z0-9]` with `subs::random_string_creator`
  (a CSPRNG), and stores **only** the room, the switch origin, the one-use pass,
  the handle and the expiry in the `cache` table (`context = 'remote_invite'`).
- `remote_invite_redeem` (called from `action_9305`):
  - rejects a malformed code before it touches the database or the rate budget;
  - rate-limits per caller address (30 tries per ten minutes, `remote_invite_hit`
    rows that expire with the window);
  - **one use**: it deletes the row and acts on the affected-row count, so two
    racing fetches cannot both redeem the same code;
  - enforces the expiry (the pass's own short life);
  - writes a secret-free audit line (`remote invite: redeemed <code> room=… from
    <addr>`) through `subs::log_writer` — **the pass is never logged**;
  - returns the room, the granted socket URL and the pass **once**.

The reply is small JSON:

```json
{ "ok": 1, "room": "wss://switch/v1/rooms/<house>/<room>/ws",
  "agent_ws": "wss://switch/…/ws?grant=<pass>", "pass": "<pass>",
  "handle": "<house>", "switch": "https://switch", "expires": 1234567890 }
```

`{ "ok": 0, "error": "…" }` with a 4xx status means the code is expired, used, or
rate-limited; the launcher shows that message.

> The redemption is a `GET` that consumes the code. Do not hand the `/invite/<url>`
> to a browser that prefetches links; give the customer the **code** and let the
> launcher fetch it. The viewer shows the code, not a live link, for this reason.

## The launcher (`remote/launcher`)

A small Rust crate, built with the same `cargo` path as the agent.

- `src/lib.rs` is the pure half and is unit-tested on any host (`cargo test`):
  code normalising and validation, HTTPS URL building (a plain `http://` is
  upgraded to `https://` except for a loopback House, matching the agent's
  `require_tls_for_remote` rule), invite-JSON parsing, and the exact
  `remote-agent --room … --pass …` command line.
- `src/http.rs` is a minimal blocking HTTPS `GET` over `native-tls` (schannel on
  Windows), with a pure, unit-tested response parser (content-length, chunked
  and close-delimited bodies).
- `src/main.rs` prompts for the House address and code if they are not passed,
  fetches the invite, validates it, and starts `remote-agent`. `--dry-run` fetches
  and validates without starting the agent; `--insecure` accepts a self-signed
  House certificate for a trial (never the default). Diagnostics go to stderr and
  never carry the pass or the granted URL; a used/expired code gets a clear
  "ask the operator for a new one".

Build (Windows x64):

```powershell
cd remote\launcher
cargo build --release            # jawnos-remote-launcher.exe
```

## The Remote access panel and the session token

The appointment **Connect** group carries a **Remote access** control
(`public/js/manager/manager/13_remote_access.js`). It is the House half of the
customer-site door:

- **Generate code** mints a room and a one-use pass and registers an
  eight-character code at the switch; the panel shows it with **Copy** and
  **Read aloud** beside a **Waiting** list.
- The customer spends the code at **https://thejunderground.com** and downloads
  the build the site names, `JawnOS-Remote-Agent-<token>.exe`.
- **Confirm** (disabled until the switch reports the code redeemed) joins the
  room the agent already sits in and opens the existing Remote screen viewer
  pre-filled. There is no second viewer.

While that viewer is live it starts a regular start appointment with
**subtype `desktop`** on the app whose Connect group opened it (the plain Remote
screen, opened from the start menu, records on the `remote` app). Stop ends that
same row through the ordinary stop path, so the appointment gets all the regular
logic - the app's switch, stock movement, usual extras and usual length
included. A second Start, or a reload whose Stop never landed, starts its own
row; the viewer closes the uuid its own hello opened.

That per-token build is the zero-argument path: run it as downloaded, or pass
`--session <token>`, and it asks the switch `GET /v1/remote/session?t=…` for the
room and pass (`remote/agent/src/session.rs`). A plain `remote-agent.exe` never
fetches, and an explicit `--room`/`--pass` wins. The token is short-lived and
bound to the address that spent the code; the pass is never logged.

The agent's other session flags: `--consent prompt|none` (the default is the
Windows prompt; `--consent=none`/`--headless` skips it) and the TURN TLS flags
`--turn-insecure` (skip platform verification for a lab switch) and
`--turn-pin <hex-sha256>` (require the TURN server's leaf certificate DER to
hash to this value). The wire contract is `docs/remote-desktop-protocol.md` §7
and §10.1.

## The installer (`installer/remote/agent.iss`)

An Inno Setup 6 script that installs **only** the agent and its launcher — never
the JawnOS tree. It:

- installs `remote-agent.exe` and `jawnos-remote-launcher.exe` under
  `{autopf}\JawnOS Remote Agent` (per-machine, so the firewall rule and tree are
  consistent for every user);
- adds the **`JawnOS Remote Agent`** inbound UDP allow rule (`netsh advfirewall`,
  all profiles) for the agent's ICE socket;
- adds two Start-menu shortcuts: **JawnOS Remote Help** (`remote-agent.exe
  --help`, the customer-initiated flow above) and **JawnOS Remote Agent**
  (`jawnos-remote-launcher.exe`, the invite-code path). No desktop icon and no
  autostart — the agent runs only for a session the customer starts;
- on uninstall, **removes the rule and the files**.

## Public downloads

The switch site publishes a deliberate split:

| URL | what it is |
| --- | --- |
| `/downloads/JawnOS-Remote-Agent.exe` | the **bare agent** (no installer) |
| `/downloads/JawnOS-Remote-Agent-Setup.exe` | the **bare agent**, same bytes |
| `/downloads/JawnOS-Remote-Agent-Installer.exe` | the **installer**, with the Start-menu help shortcut |

The site's per-token `/remote/` page downloads the bare agent and renames it
`JawnOS-Remote-Agent-<token>.exe`; the token in the filename is what makes it
fetch its session. The installer is the separate file a customer runs when they
want the Start-menu help entry. A published file is the exact signed build:
re-signing changes its bytes and invalidates the SHA-256.

### Published build (artifact v0.1.4348)

Built from the v0.1.4348 trunk and published 2026-12-03. All three public URLs
serve these exact bytes; the two agent URLs are the same file.

| URL | size (bytes) | SHA-256 |
| --- | ---: | --- |
| `/downloads/JawnOS-Remote-Agent.exe` | 4,848,640 | `68cde609b76921595dd8d0c40e112c68528ab7cb21726379b5b0b797b4afb544` |
| `/downloads/JawnOS-Remote-Agent-Setup.exe` | 4,848,640 | `68cde609b76921595dd8d0c40e112c68528ab7cb21726379b5b0b797b4afb544` |
| `/downloads/JawnOS-Remote-Agent-Installer.exe` | 3,719,048 | `8848627289834c4b4140ea25e15a2f50672249bea8d502e14ff847bda2f88029` |

The agent and launcher were cross-built on Linux for
`x86_64-pc-windows-gnu` (`remote/agent/.cargo/config.toml`), then the installer
was compiled on VM200 with Inno Setup 6.7.4 and the **JawnOS Remote Help**
Start-menu shortcut. The bundled launcher is 440,832 bytes, SHA-256
`b891aed7378ecbd9ac0c4d4724f84527c13a5b147b2a81cebb38488991762d48`.

The v0.1.4348 agent sends `{"type":"consent","state":"pending"}` when its
data channel opens and holds the contract `hello` until Allow (v0.1.4347), so
the House viewer shows *Waiting for the customer to allow…* instead of opening
Live early. The installer and Start-menu names are unchanged.

The installer carries the `CN=JawnOS Test Signing` signature (SHA-256,
DigiCert-timestamped), so Windows still reports an untrusted publisher: the
chain ends at a certificate nobody trusts, exactly as described under
[Signing](#signing). `signtool` was not on VM200 for this build, so `iscc`
produced the installer unsigned and `Set-AuthenticodeSignature` signed the
finished `Setup.exe` with the test certificate; the SHA-256 above is of the
signed bytes, taken after signing and before publishing.

Build and sign:

```powershell
# build the agent, launcher and installer in one step
powershell -ExecutionPolicy Bypass -File installer\remote\build.ps1 `
    -Sign -CertThumbprint '<thumbprint of CN=JawnOS Test Signing>'
```

`build.ps1` builds `remote\agent` and `remote\launcher` with `cargo build
--release` unless `-AgentExe` / `-LauncherExe` name prebuilt copies, then stages
the two executables and a short `README.txt`, then runs `iscc` with
`/DAgentPayloadDir` and, when `-Sign` is given, `/DUseSign` and a `SignTool`
command (`signtool sign /fd sha256 /tr <timestamp> /td sha256 …`).

The regular GitHub Windows release (`windows-release.yml`) runs this script and
publishes the installer as `JawnOS-Remote-Agent-Installer.exe` beside the bare
agent.

## Signing

### The test certificate (now)

The build signs with the **JawnOS Test Signing** certificate (SHA-256,
timestamped by DigiCert). `build.ps1` takes it by `-CertThumbprint` (a
certificate already in the machine or user `My` store, with its private key) or
by `-PfxPath`/`-PfxPassword`. This proves the signing and timestamping path. It
proves nothing about who built the file: Windows still reports an **untrusted
publisher**, because the chain ends at a certificate nobody trusts, and
SmartScreen warns. That warning is expected and is not a sign of a bad download;
the release note says so and points at the SHA-256.

### The user's CA step (real trust)

To remove the warning, sign the **same built bytes** with a certificate a
customer's machine trusts:

- a CA-issued **OV** or **EV** code-signing certificate (EV usually earns
  SmartScreen reputation at once; OV builds it up), or
- **Azure Trusted Signing**, or **SignPath Foundation** (free for public
  OSI-licensed projects; JawnOS is BSD-2-Clause).

Once the certificate is in the store, the **only** change is the thumbprint:

```powershell
powershell -ExecutionPolicy Bypass -File installer\remote\build.ps1 `
    -AgentExe <prebuilt agent> -Sign -CertThumbprint '<CA cert thumbprint>'
```

Nothing in the `.iss` changes: the `SignTool=jawnos` line and `/DUseSign` are
certificate-agnostic, and the certificate never appears in a committed file.
Always **sign, then hash, then publish** — a re-sign changes the bytes and
invalidates any published SHA-256.

## What still needs the operator

- **A certificate the customer's machine trusts.** Until then the launcher's
  HTTPS fetch to the House only succeeds against a House certificate the
  customer trusts (a real CA on the House, or the house CA installed on the
  customer's machine). `--insecure` is a trial-only escape hatch.
- **The House reachable over HTTPS** at the address the customer types. The
  House's `crest_origin`/domain must present a certificate the customer trusts;
  the invite path itself is public, but the transport is TLS.

## Security note: browser sessions on the mesh/local mail hand-over

`perl/hooks.pl` central request gate: the state-changing GET `/mail/homepage_form` poll is now covered by the CSRF `%csrf_get` origin check, and the `POST /mail/msg` mesh/local hand-over refuses visitor/guest browser sessions, which use the scoped mail websocket instead. Signed peer requests (`X-Peer-Signature`), embedded/app callers (`X-Jawn-Authorization`), websocket tokens and the three beacons remain exempt, so the remote-agent installer, invite/tunnel and mesh-peer flows described here are unchanged. Loopback address equality alone is no longer treated as a mesh proof for a proxied low-privilege browser session.
