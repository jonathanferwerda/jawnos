# systemd units

Copy a unit under `/etc/systemd/system` (system) or `~/.config/systemd/user`
(user), run `daemon-reload`, then enable the **timer**. The timer is the
schedule; the service is the oneshot it fires.

## jawnos-db-maintenance

Daily 04:00 stopped-tree pass: `scripts/settings_prune.pl`, then
`scripts/notifications_retention.pl`, then one `VACUUM` through DBD::SQLite.
Install it on the box that owns the database:

```
sudo cp scripts/systemd/jawnos-db-maintenance.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now jawnos-db-maintenance.timer
systemctl list-timers jawnos-db-maintenance.timer --no-pager
```

The service checks `~/.president/control` first. While the tree is up it prints
`skipped: tree running` and exits 0, so a busy house is not a failed timer and
`--force` does not override it. Run it by hand with
`perl scripts/db_maintenance.pl --apply` (or `--dry-run` to report only); add
`--db PATH` for a scratch copy.

## jawnos-land-*

The landing coordinator, promotion and warden units. Their install and
authority rules are in `docs/AGENTS-concurrency.md`. The coordinator is
timer-driven, but `land_enqueue.pl` nudges it so a new ticket starts a wave
now; the timer is the safety net and the trigger on a box that cannot start
the unit.
