---
name: login-ticket
description: Mint, rotate and apply the JawnOS login ticket — on this machine, on the laptop over ssh, or from the Coding agent's terminal host — without printing the secret.
---

# Login ticket

Use when someone needs to sign in with the login ticket, mint a fresh one for a client, or
apply one to a desktop app on this machine or the laptop. The ticket URL is a live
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
  `phone`. Idempotent: an active forever row is reused and the URL rebuilt for the
  current host. `--rotate` sets the old row to `rotated` and refreshes `.shots/ticket.txt` only
  when that file names the same client; `--save` writes it unconditionally.
- The row sits in box office; suspending or deleting it revokes the URL.
- `--apply` (below) stores the ticket for the desktop app in the same step.

## Apply it to a desktop app (this machine, laptop)

`jawnos-desktop` signs in with the ticket stored encrypted under `~/.config/jawnos/` (Secret
Service, Windows DPAPI, else the Fernet file `ticket.enc` + `ticket.key`). `--apply` mints (or
reuses) the ticket and stores it in one step, so the secret never prints:

```sh
perl scripts/app_ticket.pl desktop --apply            # mint here and store it for this machine's app
perl scripts/app_ticket.pl desktop --apply laptop     # mint on the laptop and store it there
```

- With a machine, `--apply` runs the peer's own `app_ticket.pl` over `scripts/remote_machine.pl`
  (each machine holds its own house, so it mints there), pipes the URL into the peer's
  `~/.local/bin/jawnosctl ticket import`, and prints only `applied on <machine>`; `--rotate`,
  `--save` and `--host` travel with it.
- From the Coding agent, call `terminal` with `"host"` set to the peer's signatorial — the
  runtime id `remote_machine.pl list` or the agents host list prints, **not** the friendly
  hostname — and run the peer's local apply:

```json
{"command":"cd ~/jawnos && perl scripts/app_ticket.pl desktop --apply","host":"<signatorial>"}
```

- `~/.local/bin/jawnosctl` manages the stored ticket: `ticket import` takes the URL from an
  argument or stdin (pipe it; never pass it as an argument), `ticket show` prints the masked URL
  (host and uuid, secret hidden), `ticket status` names the store holding it, `ticket clear`
  forgets it. A peer whose tree predates `--apply` still takes the pipe on its own script:
  `cd ~/jawnos && perl scripts/app_ticket.pl desktop | ~/.local/bin/jawnosctl ticket import`.
- Verify with `jawnosctl ticket show` (masked) and compare the uuid with the active `desktop`
  row on that machine:
  `sqlite3 -readonly ~/jawnos/database/jawnos.db "select name, uuid, status from tickets where project='app-ticket'"`.
- Restart `jawnos-desktop` only when it sits on the Gate with a dead ticket: the view tries the
  stored ticket, then the tree's `.shots/ticket.txt`, and stores whichever signs in. Never start
  `./jawn` or restart the manager for a ticket.
- Rotate only when asked: `--rotate` on that machine, then apply again (add `--save` when its
  tree fallback matters). A rotated row's old URL is revoked.
- The laptop tree keeps `.shots/ticket.txt` as the fallback the shell reads; do not write one
  machine's ticket into another machine's tree, store or database.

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
