---
name: remote-machine
description: Resolve a JawnOS remote machine by signatorial (not a hardcoded IP or secrets file) and connect over SSH when an IP address may have changed.
---

# Remote machine by signatorial

Use when connecting to another JawnOS machine over SSH (laptop, table, phone, dev,
hub, ...), or when an agent would otherwise read `.secrets/ssh.txt` or trust an
IP in `~/.ssh/config`. Machines are identified by their `signatorial` in the
house roster; `ip` moves, while `signatorial`, `fqdn` and `tailnet_ip` stay with
the machine.

## Resolve and connect

Run the resolver from the checkout (it finds the live database even from a
worktree, or use the installed `~/.local/bin/jawnos-remote` copy):

```sh
perl scripts/remote_machine.pl list
perl scripts/remote_machine.pl resolve laptop
perl scripts/remote_machine.pl resolve laptop --json
perl scripts/remote_machine.pl ssh laptop 'hostname'
perl scripts/remote_machine.pl ssh table -- 'systemctl --user status jawn'
```

Options go before the machine name (or before `--` for `ssh`): `--user`,
`--port`, `--identity`, `--address`, `--db`, `--ssh-config`, `--dry-run`.
`perl scripts/remote_machine.pl --help` lists them.

For `scp`/`rsync`, resolve first and use the printed target:

```sh
TARGET=$(perl scripts/remote_machine.pl resolve laptop --print target)
PORT=$(perl scripts/remote_machine.pl resolve laptop --print port)
scp -P "$PORT" file "$TARGET:/tmp/"
```

## How the address is chosen

The resolver reads `remote_machines` in `~/jawnos/database/jawnos.db` and matches
`<machine>` against signatorial, uuid, hostname, fqdn and advertised addresses.
An exact signatorial/uuid/name wins; a substring match must be unique, otherwise
it refuses and lists the candidates.

The dialable address is, in order:

1. the row's `fqdn` when it resolves (tailnet MagicDNS, stable across IP changes);
2. its `tailnet_ip`;
3. its `ip` (the address the peer last reported);
4. the literal addresses in its `network` map (for example `lan`);
5. the `fqdn` even when DNS is unavailable, so the error names the real host.

SSH port comes from the row's `data.ssh_port`, then a matching `~/.ssh/config`
Host block, then `config.json`, default `8022`. User and key come from a matching
`~/.ssh/config` Host block (`laptop`, `jawnos-dev`, `dev`, ...), else the row's
`data.ssh_user` when present, else `jawn`. The default key is the first existing
of `~/.ssh/id_ed25519`, `~/.ssh/id_ed25519_github`, `~/.ssh/id_ed25519_junderground`.

## Rules and fallbacks

- Never take an address from `.secrets/ssh.txt`, a hardcoded IP, or memory; never
  copy credentials into a commit, log or message.
- If a peer is not found or the match is ambiguous, show the candidates and ask
  for a hostname or signatorial; do not guess an IP.
- If the chosen route is unreachable but the peer is on the house LAN, pass
  `--address <host>` or use the `lan` candidate reported by `list`/`--json`.
- Android hosts may use a different SSH user (for example `u0_a369`); pass
  `--user` when the roster and `~/.ssh/config` do not name it.
- The resolver is read-only. It never writes the database or starts a connection
  until `ssh` execs it; `--dry-run` prints the command without connecting.
