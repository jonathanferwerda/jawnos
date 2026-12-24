---
name: login-ticket
description: Mint, rotate and apply the JawnOS login ticket — on this machine, on the laptop or tablet over ssh, or from the Coding agent's terminal host — without printing the secret.
---

# Login ticket

Use when someone needs to sign in with the login ticket, mint a fresh one for a client, or
apply one to a desktop app on this machine, the laptop or the tablet. The ticket URL is a live
credential: never print, commit, log or paste it.

## What it is

- `https://<domain>:<port>/box_office/<uuid>?s=<secret>` — `domain` and `port` come from that
  machine's `config.json` (domain fallback `127.0.0.1`; the ticket is served on `port` and
  redirects to `https://<domain>:<working_port>/manager`). Loading it mints the `president`
  session cookie for that host. The certificate is self-signed: `curl -k`.
- Each machine has its own house (its own `~/jawnos` tree and `database/jawnos.db`), so mint on
  the machine that will use the ticket. Never move one machine's ticket or database to another.
- The live token for agents on this machine is `.shots/ticket.txt` (gitignored, 0600).

## Mint a ticket

Run from the house's checkout (`~/jawnos`), as the machine's own user:

```sh
perl scripts/app_ticket.pl <client>                  # print the URL (reuse the active forever row)
perl scripts/app_ticket.pl <client> --rotate         # mint a fresh row, retire the old one
perl scripts/app_ticket.pl <client> --save           # also write .shots/ticket.txt (0600)
perl scripts/app_ticket.pl <client> --host <host>    # pin the origin for this ticket
```

- `<client>` is the `tickets` row `name` (`project='app-ticket'`), for example `desktop`,
  `phone`, `tablet`. Idempotent: an active forever row is reused and the URL rebuilt for the
  current host. `--rotate` sets the old row to `rotated` and refreshes `.shots/ticket.txt` only
  when that file names the same client; `--save` writes it unconditionally.
- The row sits in box office; suspending or deleting it revokes the URL.

## Apply it to a desktop app (this machine, laptop, tablet)

`jawnos-desktop` signs in with the ticket stored encrypted under `~/.config/jawnos/` (Secret
Service, Windows DPAPI, else the Fernet file `ticket.enc` + `ticket.key`). `~/.local/bin/jawnosctl`
manages it:

```sh
jawnosctl ticket import     # URL from an argument, or stdin when no argument (pipe it)
jawnosctl ticket show       # masked URL: keeps host and uuid, hides the secret
jawnosctl ticket status     # which store holds it
jawnosctl ticket clear      # forget it
```

Mint (or reuse) and store in one pipe so the secret never prints:

```sh
# Zed/shell: ssh through the resolver (skill remote-machine)
perl scripts/remote_machine.pl ssh laptop 'cd ~/jawnos && perl scripts/app_ticket.pl desktop | ~/.local/bin/jawnosctl ticket import'
```

From the Coding agent, call `terminal` with `"host"` set to the peer's signatorial — the runtime
id `remote_machine.pl list` or the agents host list prints, **not** the friendly hostname — and
the same command:

```json
{"command":"cd ~/jawnos && perl scripts/app_ticket.pl desktop | ~/.local/bin/jawnosctl ticket import","host":"<signatorial>"}
```

- Verify with `jawnosctl ticket show` (masked) and compare the uuid with the active `desktop`
  row on that machine:
  `sqlite3 -readonly ~/jawnos/database/jawnos.db "select name, uuid, status from tickets where project='app-ticket'"`.
- Restart `jawnos-desktop` only when it sits on the Gate with a dead ticket: the view tries the
  stored ticket, then the tree's `.shots/ticket.txt`, and stores whichever signs in. Never start
  `./jawn` or restart the manager for a ticket.
- Rotate only when asked: `--rotate` on that machine, then import the new URL on it (add
  `--save` when its tree fallback matters). A rotated row's old URL is revoked.
- The laptop and tablet trees keep `.shots/ticket.txt` as the fallback the shell reads; do not
  write one machine's ticket into another machine's tree, store or database.

## Phone and Android app

`perl scripts/app_ticket.pl phone --save` on the house writes `.shots/ticket.txt`, which the
Android app's Open UI button reads. Opening the URL once on the device puts the session on the
fqdn origin its installed PWA lives on.

## Rules

- Never echo the URL or its `s=` secret; mask it (`jawnosctl ticket show`, or
  `perl scripts/app_ticket.pl desktop | sed 's/?s=.*/?s=***/'`) and pipe it into `ticket import`
  instead of passing it as an argument (shell history and `ps` would show it).
- Do not rotate a client's ticket unless it was asked for; a rotation revokes the old URL.
- Revoke a lost or leaked client in box office (suspend/delete its row) or rotate it and
  re-apply.
