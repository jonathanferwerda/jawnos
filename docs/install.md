# Installing JawnOS

JawnOS installs five ways: the Linux desktop app, the JawnOS OS image, the Windows app, the Android app/Termux build, and the Debian/Manjaro packages. The headless server runs directly from the checkout (`./jawn`, including in an LXC guest). The first run does most of the work; the per-platform sections here are the do-it-yourself fallback.

The supported platforms are the Linux desktop app, Android/Termux and the headless server. The Windows app, the JawnOS OS image and the Debian/Manjaro packages are provided best-effort. The Docker server install is no longer offered.

## Requirements

- Perl 5 with the CPAN modules the app uses (`Mojolicious`, `Mojo::SQLite`, `Minion`, `Sereal`, `Crypt::Simple` and friends).
- A handful of command-line tools: `ffmpeg`, `imagemagick`, `tesseract`, `sqlite3`, `qrencode`, `zbar`, `espeak`, `curl`, `rsync`, `openssl`, `sshpass`, `ripgrep` and `autossh`.
- Optional, for the full feature set: `ollama` (local AI models), and a `whisper.cpp` build with the base model (audio transcription).
- Optional, for the Linux desktop app (`../desktop/`, the phone's dashboard and BLE bridge on a computer): `python3-gi`, `python3-dbus`, BlueZ, **PySide6 with Qt WebEngine** and the Qt **Wayland** platform plugin; a **colour emoji font** (Noto Color Emoji) so Chat's SMS emoji draw; and the **VA-API driver for your GPU** — without it video decodes in software (choppy, and heavy on the CPU). See [`../desktop/README.md`](../desktop/README.md#media-and-video).

You do not have to install any of this by hand: the first time you run `./jawn` it checks for every dependency and offers to install whatever is missing. The per-platform sections below are the manual path.

To check (and optionally install) dependencies on their own:

```
perl scripts/jawnos_deps.pl           # report, then offer to install
perl scripts/jawnos_deps.pl --report  # report only; exits non-zero if anything is missing
perl scripts/jawnos_deps.pl --sh      # print the install commands as a shell script
perl scripts/jawnos_deps.pl --desktop # also check/install the desktop's Qt WebEngine view
                                      # and the colour emoji font Chat's SMS emoji need
```

## What you can install today

- **The Linux desktop app.** `./desktop/install.sh` installs the app, CLI and dashboard under `~/.local` and installs any missing distro packages through `scripts/jawnos_deps.pl --desktop --install`; the three commands also run in place from a checkout. The tree ships no prebuilt desktop package.
- **The JawnOS OS image.** `desktop/mkosi/` is the image seed (Arch first, Debian second): `perl scripts/mkosi_build.pl` builds one artefact that boots as a live USB and installs to disk. The built image is published from jawnos.ca (dl.jawnos.ca).
- **Windows.** `installer/windows/` builds a per-user `JawnOS-<version>-Setup.exe` (Inno Setup 6) over a bundled Strawberry Perl runtime, and a native per-user MSI with WiX. The current build carries a **self-signed test signature** (`CN=JawnOS Test Signing`), so Windows reports an untrusted publisher; a CA-issued certificate is still to come.
- **Android and Termux.** The Android app plus its runtime, or the Termux build below.

## Linux desktop app

```sh
./desktop/install.sh
```

It installs the desktop app, CLI and dashboard under `~/.local`; the same commands run in place from a checkout. Missing distro packages (PySide6 Qt WebEngine, WebKitGTK, the colour emoji font, PyGObject/dbus/BlueZ) are installed through `scripts/jawnos_deps.pl --desktop --install` before the installer prints Done.; `--no-deps` leaves them for you. The app is the Qt WebEngine view, and video wants the VA-API driver named above. Details: [`../desktop/README.md`](../desktop/README.md).

## JawnOS OS image

```sh
perl scripts/mkosi_build.pl
```

The seed in `desktop/mkosi/` builds one artefact that boots as a live USB and installs to disk. Arch is the primary seed, Debian the second.

## Windows

`installer/windows/` builds `JawnOS-<version>-Setup.exe` (Inno Setup 6) over a bundled Strawberry Perl runtime; `installer/windows/build-msi.ps1` builds a native per-user MSI from the same payload with WiX 3.14. Details and the signing note: [`../installer/windows/README.md`](../installer/windows/README.md).

## Android (Termux)

Install F-Droid, then install **Termux** and **Termux:api** from it.

In Termux:

```
termux-setup-storage

pkg install openssh termux-api espeak build-essential \
perl tesseract imagemagick zip sqlite sshpass openssh \
curl sox iproute2 libqrencode rsync zbar ffmpeg ripgrep tmux \
autossh android-tools ollama termux-services

cpan App::cpanminus

cpanm Net::SSLeay

cpanm --notest --force Mojolicious::Lite \
 Net::SSLeay CryptX \
 WWW::Mechanize Time::Piece Time::Duration \
 Date::Parse Hash::Merge Encode Data::Dumper \
 File::Find File::Slurp Number::Format \
 SQL::Abstract Mojo::SQLite Data::UUID \
 Mojolicious::Plugin::RenderFile \
 LWP::UserAgent Crypt::Simple File::Type \
 HTML::Strip URI::Encode LWP::Protocol::https \
 URI::Escape MIME::Base64 Math::Trig List::Util \
 Net::IMAP::Client MIME::Parser \
 Email::Stuffer Authen::SASL \
 Minion Minion::Backend::SQLite Mojo::IOLoop::ReadWriteFork \
 Sereal::Encoder WebService::Ollama

# Piper, for the natural speech voice: glibc-repo adds the repo glibc-runner needs
# (Termux is bionic, so the glibc Piper build runs under glibc-runner)
pkg install -y glibc-repo && pkg install -y glibc-runner
```

`perl scripts/jawnos_deps.pl` installs Piper (engine and voices) and whisper.cpp (native on Termux, the wheel on a desktop) for you as "extras", and re-runs on every code update; the `pkg install` line above is the manual equivalent for Piper.

Activate developer settings: go to **Settings → About Device → Software Information** and tap **Build Number** seven times. In **Developer options**, turn on **Wireless debugging**, tap it, then pair the device:

```
adb pair ip:port
adb connect ip:port
adb shell settings put global settings_enable_monitor_phantom_procs 0
adb shell settings put global max_phantom_processes 2147483647
```

```
cd jawnos

chmod +x jawn

./jawn
```

## Debian

```
sudo apt update; sudo apt upgrade;
sudo apt install lib32z1-dev cpanminus \
ssh espeak build-essential zip openssl libssl-dev \
perl tesseract-ocr imagemagick sqlite3 sshpass \
ssh curl sox iproute2 qrencode rsync ffmpeg ripgrep libbarcode-zbar-perl \
tmux autossh net-tools ollama

# For the Linux desktop app (desktop/): the Qt WebEngine view (the only engine)
# and hardware video decode. It ALSO needs the VA-API driver for your GPU (pick
# one below), or HD video decodes in software and is choppy.
sudo apt install python3-gi python3-dbus bluez python3-pyside6.qtwebenginewidgets \
vainfo fonts-noto-color-emoji
#   Intel (Gen8+):  sudo apt install intel-media-va-driver-non-free
#   Intel (older):  sudo apt install i965-va-driver
#   AMD / Mesa:     sudo apt install mesa-va-drivers
#   NVIDIA:         sudo apt install nvidia-vaapi-driver
# Confirm hardware decode with:  vainfo

sudo cpanm --notest --force Mojolicious::Lite \
 WWW::Mechanize Time::Piece Time::Duration \
 Date::Parse  Hash::Merge Encode Data::Dumper \
 File::Find File::Slurp Number::Format \
 SQL::Abstract Mojo::SQLite Data::UUID \
 Mojolicious::Plugin::RenderFile \
 LWP::UserAgent Crypt::Simple File::Type \
 HTML::Strip URI::Encode LWP::Protocol::https \
 URI::Escape MIME::Base64 Math::Trig \
 List::Util Net::SSLeay \
 Net::IMAP::Client MIME::Parser \
 Email::Stuffer Authen::SASL \
 CryptX Minion Minion::Backend::SQLite
 Mojo::IOLoop::ReadWriteFork Sereal::Encoder \
 WebService::Ollama
```

Edit `/etc/ssh/sshd_config`:

```
MaxSessions 1000000
```

Create swap, if you have not already:

```
sudo fallocate -l 2G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile

echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
```

```
cd jawnos
./jawn
```

## Manjaro

```
sudo pacman -Syu
sudo pacman -S base-devel cpanminus sqlite3 ripgrep \
chromium xclip rsync sshpass certbot zip \
imagemagick espeak-ng tesseract xsane sox \
net-tools xdotool qrencode zbar fprintd \
autossh lm_sensors ollama cmake python-pip

# For the Linux desktop app (desktop/): the Qt WebEngine view (the only engine)
# and hardware video decode. It ALSO needs the VA-API driver for your GPU (pick
# one below), or HD video decodes in software and is choppy.
sudo pacman -S pyside6 qt6-webengine qt6-wayland \
python-gobject python-dbus bluez bluez-utils \
libva-utils noto-fonts-emoji
#   Intel Gen8+:  sudo pacman -S intel-media-driver
#   Intel older:  sudo pacman -S libva-intel-driver
#   AMD:          sudo pacman -S libva-mesa-driver
# Confirm hardware decode with:  vainfo

git clone https://github.com/ggml-org/whisper.cpp
cd whisper.cpp
make

# Fetch the base model configuration
bash ./models/download-ggml-model.sh base

# Offline speech-to-text: whisper.cpp. On a desktop the installer puts the
# pywhispercpp wheel, the base, base.en-q5_1 and tiny models, and the whisper-cli/
# whisper-server wrappers under ~/.local/share/jawnos/whisper with no cmake and
# no sudo. On Termux it builds whisper.cpp natively (static, no OpenMP) and
# installs the same wrappers and models. The phone/tablet app runtime has no
# compiler, so the prebuilt arm64 binaries are installed there; either way the
# device transcribes on its own (the app runtime cannot exec its own data
# directory, so the engine is opened by /system/bin/linker64 there). Configure ->
# Plat offers "whisper.cpp · this machine" for Transcription; a hand-built
# whisper.cpp in ~/whisper.cpp is preferred when present, and
# The installer includes the English-only base.en-q5_1 the runtime prefers for
# English; `--whisper-model=small.en-q5_1` adds a larger one.
perl scripts/jawnos_deps.pl --extras-only --install

sudo cpanm --notest --force Mojolicious::Lite \
 WWW::Mechanize Time::Piece Time::Duration \
 Date::Parse Hash::Merge Encode Data::Dumper \
 File::Find File::Slurp Number::Format \
 SQL::Abstract Mojo::SQLite Data::UUID \
 Mojolicious::Plugin::RenderFile \
 LWP::UserAgent Crypt::Simple File::Type \
 HTML::Strip URI::Encode LWP::Protocol::https \
 URI::Escape MIME::Base64 Math::Trig \
 List::Util Net::SSLeay \
 Net::IMAP::Client MIME::Parser \
 Email::Stuffer Authen::SASL \
 CryptX Minion Minion::Backend::SQLite \
 Mojo::IOLoop::ReadWriteFork Sereal::Encoder \
 WebService::Ollama
```

## Database engine rollback (jawnql opt-in / slice 10)

The jawnql encrypted engine is the preferred engine when a jawnql daemon is configured and reachable (slice 10 default flip, job 00001105): with `JAWNOS_JAWNQL_SOCKET` set and the daemon reachable, `subs::database_grabber` -> `JawnOS::DB->house_connection` uses jawnql, `JAWNOS_DATABASE_ENGINE=sqlite` is the explicit opt-out, and an absent or unreachable daemon keeps the SQLite fallback. The SQLite runtime (`DBD::SQLite`, `DBI`, `Mojo::SQLite`, `sqlite3`) is still installed on every platform while that fallback and the in-flight scorecard budgets remain; runtime removal is the last slice-10 step, after the rollback drill and the scorecard budgets pass.

Before any default cutover, run the rollback drill (full procedure in `docs/jawnql.md`, slice 10 dual-read section):

1. Keep SQLite the default and keep a sealed SQLite backup plus a verified migration bundle: build the bundle with `perl scripts/jawnql_import_sqlite.pl --source database/jawnos.db --dest DIR` and verify it with `--verify --source database/jawnos.db --dest DIR`; do not remove SQLite before the drill passes. Run the shadow comparison on a copy, never on the live SQLite file.
2. Run the live dual-read shadow against a copy (the jawnql leg is enabled through `scripts/jawnql_dualread_adapter.pl`):
   `perl scripts/jawnql_dualread.pl --sqlite-db COPY --queries t/fixtures/jawnql-dualread-queries.sql --live --require-jawnql --json --report REPORT`
   (add `--jawnql-bin PATH` for a non-staged engine binary) plus `perl scripts/run_tests.pl t/jawnql-dualread.t`. Every `mismatch`, `jawnql_error` or `sqlite_error` is a cutover blocker; every `jawnql_pending` records its blocker (`ROW_EXPORT_PENDING` while the row-returning read dispatch is pending, `PLAN_LOWER_UNSUPPORTED` for shapes the engine cannot lower, `ENGINE_*` when the engine binary/bench path is absent). `--require-jawnql` makes any pending query fail the gate (exit 1). The 2026-12-30 live run (job 00000957) is recorded in `docs/jawnql.md` (slice 10): zero mismatches on the SQLite baseline, with the live leg still pending on the exact blockers listed there — the default is **not** flipped until those clear. Re-run 2026-12-31 on a fresh copy (engine v0.1.8283): again zero mismatches, 7 `ROW_EXPORT_PENDING` (row counts match SQLite, and all 7 report bench-digest parity `match` — engine result digest equals the SQLite bench-style digest) and 3 `EXEC_UNKNOWN_TABLE` on the `count(*)` queries, rollback drill exit 0 — the default stays SQLite until the row-returning read dispatch and the `count(*)` lowering clear. After the bench `count(*)` fix (v0.1.8313) the same run is **10/10 queries digest-match** (row counts 1/20/1/20/5/20/1/20/20/20; 0 mismatch, 0 errors, `ROW_EXPORT_PENDING` on all 10 for the typed row export) — With `jawnql bench --rows` (bench exports the executed rows) and the dual-read adapter rebuilding the typed cell wire, the same copy now compares as **10/10 typed row match** (0 pending, 0 mismatch, 0 errors) — the default stays SQLite until the FTS virtual-table MATCH lowering (job 00001024) and the scorecard budgets pass.
3. Engine selection (slice 10 default flip, job 00001105): the environment `JAWNOS_JAWNQL_SOCKET` configures the jawnql daemon socket and `subs::database_grabber` passes it with `JAWNOS_DATABASE_ENGINE` to `JawnOS::DB->house_connection`. With no explicit engine, `house_connection` prefers jawnql when a `run_ir` backend or a jawnql socket is configured and connects, and falls back to SQLite when the socket is absent or unreachable. `JAWNOS_DATABASE_ENGINE=sqlite` is the explicit opt-out and wins over a configured socket/backend; `JAWNOS_DATABASE_ENGINE=jawnql` still forces the jawnql preference with the same fallback. Enable jawnql only after the dual-read is green with no pending/mismatch/error.
4. Tested rollback drill (automated, on a copy; the source is never written):
   `perl scripts/jawnql_dualread.pl --sqlite-db COPY --rollback-drill --json --report REPORT`
   It writes a marker row on the copy through the default engine, then reads it back (a) with the jawnql opt-in requested but the daemon socket unreachable (SQLite fallback) and (b) with the opt-in off; exit 0 only when all three steps serve from SQLite with the marker intact. To roll back a live shadow profile, unset `JAWNOS_DATABASE_ENGINE`/`JAWNOS_JAWNQL_SOCKET` (engine selection returns to the SQLite default), restart with `perl scripts/restart.pl --reason "rollback: database_engine=sqlite"`, and confirm the Manager and storage reads serve from SQLite with no data loss.
5. Re-run the read workload / dual-read check on SQLite; retain the sealed `.enc` backup and the `jawnql-import-sqlite/1` bundle as recovery copies until the drill passes on a copy.

See `docs/jawnql.md` (slice 10, jobs 00000710 and 00000890).

## SQLite runtime-dependency removal prep (slice 10)

Runtime SQLite removal is the final slice-10 step. The default flip landed in job 00001105 (`JawnOS::DB->engine_for`/`house_connection`: jawnql preferred when a `run_ir` backend or `JAWNOS_JAWNQL_SOCKET` is configured and connects, `JAWNOS_DATABASE_ENGINE=sqlite` opt-out, SQLite fallback) and the lazy SQLite handle landed in job 00001111 (`house_connection` opens the SQLite handle only for the SQLite engine; a jawnql connection opens it lazily only when `sqlite()`/`dbh()` is asked, and a missing `Mojo::SQLite` reports a clear rollback message). The removal itself is still gated: the scorecard budgets are in flight (jobs 00001100 durable retrieval import, 00001101 retrieval latency, 00001103 FTS search latency) and the CI/Perl test suite still needs `Mojo::SQLite`/`DBD::SQLite` (`test-suite.yml` keeps them until the gate is green). Every entry below stays installed until those clear; this remains the removal inventory, not a removal. Safe piece landed (job 00001111 step 2): the CI schema seed no longer calls the `sqlite3` CLI - `platform-p0.yml` and `test-suite.yml` build `database/jawnos.db` with `JawnOS::Database::Bootstrap::build_from_schema` (Perl, DBD::SQLite); the `sqlite3` package, the CPAN SQLite modules and the installer probes stay until the gate is green (`t/139-firstboot-seed.t` still uses the CLI and `scripts/jawnos_deps.pl` still lists it).

| Area | File | Entries to remove after the flip |
| --- | --- | --- |
| CI portable (Linux) | `.github/workflows/platform-p0.yml` | `Mojo::SQLite`, `Minion::Backend::SQLite` and `DBD::SQLite` CPAN modules; the `sqlite3` apt package (the schema seed is now `JawnOS::Database::Bootstrap::build_from_schema` in Perl, job 00001111). |
| CI test suite | `.github/workflows/test-suite.yml` | `libsqlite3-dev` and `sqlite3` packages; `Mojo::SQLite`, `Minion::Backend::SQLite` and `DBD::SQLite` CPAN modules (the schema seed is now `JawnOS::Database::Bootstrap::build_from_schema` in Perl, job 00001111). |
| CI Windows release | `.github/workflows/windows-release.yml` | `Mojo::SQLite`, `Minion::Backend::SQLite` and `DBD::SQLite` CPAN modules in the Strawberry Perl/test bundle. |
| Windows installer | `installer/windows/install.ps1` (`installer/windows/README.md` seed note) | the `-MMojo::SQLite` and `-MDBD::SQLite` module checks; the first-run seed note that mentions `sqlite3`. |
| Docs install lists | `docs/install.md` | `Mojo::SQLite`, `Minion::Backend::SQLite`, `sqlite3` and `libsqlite3-dev` entries in the Linux/Debian/Arch package lists. |
| Runtime parts | `docs/runtime-parts.md` | the core boot set `sqlite3` (the Android/Termux runtime prefix is built from this list). |

Not in this list by design: the jawnql importer/dual-read tools (`scripts/jawnql_*.pl`) and the read-only query client's SQLite fallback stay until the default flip; `docs/jawnql-sites.md` records the remaining `sqlite3` CLI sites (VACUUM, the doctor cross-version check, the on-phone `app_migrate.pl` path).

Gate before removal: `perl scripts/jawnql_dualread.pl --live --require-jawnql` on the house read workload exits 0 with zero `jawnql_pending`/`mismatch`/`jawnql_error` (every query digest- or row-matched), the tested rollback drill (`--rollback-drill`) exits 0, and the scorecard budgets pass. Until then this section is the removal checklist, not a removal. Latest re-run (2027-01-01, jawnql 0.1.8374 on a fresh snapshot of the live house DB): 10/10 typed-row match, 0 pending/mismatch/error, rollback drill `data_intact: true` exit 0 — the live parity gates are clean; the default flip still waits on the scorecard search/retrieval budgets (jobs 00001095, 00001096). Update 2026-12-31 (job 00001105): the default flip landed; removal still waits on the scorecard budgets (jobs 00001100, 00001101, 00001103) and the fallback's `Mojo::SQLite`/`DBD::SQLite` requirement.

## Minion queue opt-in (jawnql backend, slice 9, job 00000888)

Minion queues stay on SQLite (`~/.president/minion.db`) by default. To use the jawnql backend, set the setting `misc/minion_backend` to `jawnql` (or `JAWNOS_MINION_BACKEND=jawnql` for one process): `Archive.pm minion_grabber` then builds `Minion::Backend::JawnQL` in DB-backed mode over the local `jawnqld` Queue=11 socket. The socket is `misc/minion_jawnql_socket` or `JAWNQL_SOCKET`, else the daemon default (`$XDG_RUNTIME_DIR/jawnqld.sock`, else `~/.president/jawnqld.sock`). The DB-backed backend covers enqueue/dequeue/finish/fail/remove through the Queue opcode; `list_jobs`, `stats` and `retry_job` return `SVC_UNSUPPORTED` until their Queue bodies land (`docs/jawnql.md`, slice 9).

## Read-only jawnql query client (slice 9, job 00000955)

Scripts and the desktop Python readers query through one read-only seam while SQLite stays the default and fallback:

- `perl scripts/jawnql_query.pl --db PATH "SQL"` replaces the read-only `sqlite3 -readonly` calls in `scripts/tools/{db-state,heat-watch,sync-watch}.sh` and `scripts/gallery/run.sh` (also `--header`, `--separator`, `--json`, `--timeout`). It refuses writes, writing pragmas and multi-statement input, runs through the DBI/DBD::SQLite read-only handle, and prefers a jawnql query command when `JAWNQL_QUERY_CMD` (or `--jawnql-cmd`) is set: the command speaks the one-JSON-line row-export wire (`{"sql":...}` on stdin, `{"columns":[...],"rows":[[[type,value],...]]}` on stdout; trailing `--db PATH --json`). A `{"pending":...}` or `{"error":...}` answer falls back to SQLite under `--backend auto` and fails under `--backend jawnql`.
- `desktop/jawnos_desktop/jawnql_client.py` is the Python twin (`readonly_connect`, `query`, and a `--db PATH SQL` CLI) behind `core.py`/`qt_shell.py`, `scripts/alibaba_credits.py` and the gallery seed scripts (build-time fixtures use `connect_write`). The same `JAWNQL_QUERY_CMD` leg is preferred, then the SQLite `mode=ro` fallback; no desktop Python file imports `sqlite3` directly.
- The DBI lib sites use DBD::SQLite's backup API (`sqlite_backup_to_file`), schema replay with `sqlite_allow_multiple_statements`, and direct queries instead of shelling out to `sqlite3`. The deliberate remaining `sqlite3` calls are named in `docs/jawnql-sites.md` (VACUUM in `settings_prune.pl`/`notifications_retention.pl`, the doctor's cross-version integrity comparison, the on-phone `app_migrate.pl` path).

Tests: `t/jawnql-query-cli.t` (Perl wrapper and Python client, write refusal, jawnql-first and fallback, call-site wiring).

## First run

From the `jawnos` directory:

```
chmod +x jawn
./jawn
```

On the first run — or any time `config.json` is missing — JawnOS walks you through setup:

1. **Dependencies.** `scripts/jawnos_deps.pl` checks for the required command-line tools and Perl modules and offers to install anything that is missing (using `apt`, `pacman` or Termux's `pkg`, plus `cpanm`). It also reports which key-derivation features OpenSSL offers: recovery shares use Argon2id (from OpenSSL 3.2+, or from the `argon2` tool with the same parameters where OpenSSL is older), falling back to scrypt and then PBKDF2 only when neither provider is present, and the share records the one it used. No libsodium or compiler is needed — the Ed25519 → X25519 conversion is plain Perl on top of CryptX.
2. **`config.json`.** By default the first run **seeds it without a browser**: it writes the defaults (or the answers in `JAWNOS_NAME`, `JAWNOS_EMAIL`, `JAWNOS_DOMAIN`, `JAWNOS_LANGUAGE`, `JAWNOS_ARCHIVE_DIR`, `JAWNOS_DEVICE` and `JAWNOS_THEME`) and carries on. Set `JAWNOS_WIZARD=1` to open the web wizard at <http://127.0.0.1:3210/wizard> instead, where you can fill in your name, device, ports and media folders. Either path writes `config.json`. The `signatorial` is a file that will not change — JawnOS reads it at start-up, hashes it and uses it to encrypt cookies; leave that field blank and the wizard generates one.
3. **Database.** There is nothing to pick or move. Setup builds the machine's one database, `database/jawnos.db`, from the shipped factory seed (`database/initial.enc`) and prints a numeric unlock code it generated. Write that code down — you type it at the gate screen to unlock JawnOS. The copy it seals into `database/backups/` is the app's own backup; `initial.enc` stays the factory template (regenerate it with `perl scripts/factory_seed.pl`).

When setup finishes JawnOS boots. Open the gate at `https://127.0.0.1:<working_port>/gate` with the new database listed and enter your unlock code to get in (the wizard path opens the browser for you; the seed path prints the code and paths).

To re-run setup later, start with `./jawn --setup` (it seeds again by default; `JAWNOS_WIZARD=1 ./jawn --setup` opens the wizard). To run just the wizard:

```
perl scripts/jawnos_setup.pl              # opens at http://127.0.0.1:3210/wizard
perl scripts/jawnos_setup.pl --port 4000  # use a different port
perl scripts/jawnos_setup.pl --no-browser # don't try to open a browser
```
