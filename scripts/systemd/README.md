# systemd units

Copy a unit under `/etc/systemd/system` (system) or `~/.config/systemd/user`
(user), run `daemon-reload`, then enable the **timer**. The timer is the
schedule; the service is the oneshot it fires.

## jawnos-db-maintenance

Daily 04:00 stopped-tree pass: `scripts/settings_prune.pl`, then
`scripts/notifications_retention.pl` (blank rows and rows older than 30 days), then one `VACUUM` through DBD::SQLite.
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

## jawnos-db-integrity

Every six hours, a read-only `PRAGMA quick_check` through DBD::SQLite (the
engine the app uses). It takes no write lock, so it runs whether or not the
house is up; it needs no stopped-tree window. A damaged page, or an index that
no longer matches its table, exits 1, so the unit is marked failed and the
journal names the lines. The verdict is also written to
`~/.local/state/jawnos/db_integrity.json` for the Sys panel and the Guide.
Install it beside the maintenance timer:

```
sudo cp scripts/systemd/jawnos-db-integrity.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now jawnos-db-integrity.timer
systemctl list-timers jawnos-db-integrity.timer --no-pager
```

The system `sqlite3` may disagree about an expression index whose key carries
a decimal (a cross-version note, not damage). The check uses the app's engine,
which is the authority. Run it by hand with `perl scripts/db_integrity.pl` (or
`--db PATH --json` for a scratch copy).

## jawnos-mobile-build

The automatic mobile builder runs every five minutes on the builder box and
builds when `origin/working` changed the Android engine inputs; the app is now
part of the tree under `android/`:

- engine changes build `libjawn_audio.so`/`libjawn_ui.so` and publish the
  `engine` runtime part + `jawnrt.json` with `app_publish.pl --runtime-only`;
- changes under `android/` build the signed APK from a worktree, land the version
  bump through the queue and publish the APK; the bump does not retrigger a build.

State and logs are in `~/.local/state/jawnos/mobile-build/`. Install it on the
box with the Android SDK/NDK, Rust, `gh` and the app keystore:

```
sudo cp scripts/systemd/jawnos-mobile-build.{service,timer} /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now jawnos-mobile-build.timer
systemctl list-timers jawnos-mobile-build.timer --no-pager
```

## jawnos-land-*

The landing coordinator, testing candidate, release and warden units. Their
install and authority rules are in `docs/AGENTS-concurrency.md`. The chain is
`working -> testing -> main`: the coordinator lands tested waves on `working`,
`jawnos-land-testing` gates the newest working tip and moves `testing` (daily at
05:00, after the Monday 04:00 release, leaving the primary on main), and
`jawnos-land-promote` releases `testing` to `main` on the weekly timer. Both
promotion units pass `--jobs 2 --nice 10`, so their suites yield to the
coordinator's landing wave; they take per-destination
promotion locks, not the land lock, so testing and main can run at the same
time. The coordinator is timer-driven, but
`land_enqueue.pl` nudges it so a new ticket starts a wave now; the timer is the
safety net and the trigger on a box that cannot start the unit.
