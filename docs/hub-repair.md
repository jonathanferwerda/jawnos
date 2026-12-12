# Hub start and repair

The hub’s JawnOS master has a failure mode the other machines rarely show: the
processes are still in the table but the control socket is gone. `restart.pl`
then says “no master is listening” while `./jawn` and `President.pl` have been
running for days. Treat that as a hung tree, not a stopped one.

## One step

```sh
ssh hub 'cd ~/jawnos && perl scripts/house_repair.pl'
```

It is safe to run repeatedly. `--status --json` is the read-only form for a
monitor; it exits 0 only when the control socket answers.

## What it does

1. Checks `~/.president/control` and `scripts/restart.pl --status`.
2. Stops `jawnos.service`, then uses `scripts/manager_killer.pl master
   --cwd=<this checkout>` to remove a manual or hung tree for this checkout.
3. Installs `~/.config/systemd/user/jawnos.service` from
   `scripts/systemd/jawnos.service` and runs `systemctl --user daemon-reload`.
4. `systemctl --user enable --now jawnos.service`.
5. Enables linger for the user when it can, so the user manager survives the
   SSH session ending.
6. Waits up to 90 seconds for `~/.president/control` and a started status.

If the machine has a local Ollama on `11435` or `11434` and no
`mail/ollama_embed_url` row, the repair also sets that local `/api/embed`
endpoint for this device. That is the fix for an index build that answers
`Unauthorized` on the hub: without the row it was falling through to the
hosted endpoint.

The unit runs `/usr/bin/perl %h/jawnos/jawn`, restarts on failure after 15
seconds, and keeps the journal. It is the supervised start, not a detached
shell process.

## Hub specifics

- There is no `sudo` for `jawn` in the hub guest. The user manager is enough;
  the unit lives under `~/.config/systemd/user`.
- If `Linger` is still `no`, enable it once through the Proxmox host:

  ```sh
  ssh ks5 'sudo -n pct exec 101 -- loginctl enable-linger jawn'
  ```

- The Ollama embed container is independent. Do **not** restart
  `jawnos-embed` to fix the house; the house restart is only for its own tree.
- Administer the container itself through `ks5`:
  `ssh ks5 'sudo -n pct exec 101 -- docker ps'`.

## Verify

```sh
perl scripts/restart.pl --status
systemctl --user status jawnos --no-pager
perl scripts/evaluation_index.pl --report
```

Then fill the report index if the slow tick has not already:

```sh
perl scripts/evaluation_index.pl --build --if-stale
```

## Logs

```sh
journalctl --user -u jawnos -n 100 --no-pager
tail -100 ~/manager.log
```
