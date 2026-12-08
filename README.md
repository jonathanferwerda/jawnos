# JawnOS

**A personal, self-hosted operating environment.** JawnOS runs as an ordinary application and opens as a desktop in your browser.

[jawnos.ca](https://jawnos.ca) · [Sponsor](https://github.com/sponsors/jonathanferwerda)

JawnOS is not an OS in the kernel sense. One Perl codebase sits behind the Linux desktop app, the headless server and the Android build; each machine keeps its own SQLite database, and machines stay in sync peer-to-peer with no central server. It gathers the things one person actually does with a computer into one place: files and media, appointments and tasks, budgets and invoices, inventory and mail, notes and location history, maps, AI assistance and a spoken interface. It also integrates with the LilyGo T-Watch S3, T-Deck (Plus, with GPS) and Raspberry Pi Pico 2W.

## What holds it together

- **One big table, a few satellites.** The appointment is the atom: a timestamped record with a type, status, duration and body. Files, invoices, measurements, calls and notes are appointments underneath, so they can refer to one another and one window can gather everything about a record.
- **One house, many machines.** Every device runs the same software and keeps its own database. Code, data and backups move between them on a newest-wins rule; a deletion travels as a tombstone until every device acknowledges it.
- **Everything is an app.** Each app is a record type with its own window, icon, colour, measures, budgets, rules and settings. The catalogue is data, so an app can be renamed, merged, themed or hidden without a new build.
- **Local first, AI optional.** The core runs offline against a local database. AI features use a local Ollama model or a chosen provider.
- **The interface can be reshaped.** Bars, borders, materials, colour schemes, icon sets, languages and zoom are settings, explained by the built-in guide.

## How it's built

Perl with Mojolicious, SQLite for data, Sereal over Unix sockets between processes, Minion for background jobs and WebSockets for live updates. The browser UI is Embedded-Perl templates plus jQuery; audio and video use Rust engines under `engine/`, and the boards run PlatformIO firmware under `jp/`, `jt/` and `jw/`. Deeper notes live in `docs/`.

## Install

The first run of `./jawn` installs missing dependencies, seeds `config.json` and builds the encrypted database, then prints the unlock code:

```sh
./jawn
```

Other install paths:

- **Docker (server):** `docker compose up -d --build` → <https://127.0.0.1:45545/> · [`docs/docker.md`](docs/docker.md)
- **Linux desktop app:** `./desktop/install.sh` · [`desktop/README.md`](desktop/README.md)
- **JawnOS OS image:** `perl scripts/mkosi_build.pl` · [`desktop/mkosi/`](desktop/mkosi/)
- **Windows:** Setup.exe or MSI from [`installer/windows/`](installer/windows/) · [`README`](installer/windows/README.md)
- **Android:** the app and the Termux build; see [jawnos.ca](https://jawnos.ca).

JawnOS needs Perl 5 and its CPAN modules, plus `ffmpeg`, `imagemagick`, `tesseract`, `sqlite3`, `qrencode`, `zbar`, `espeak`, `curl`, `rsync`, `openssl`, `sshpass` and `autossh`. Ollama and whisper.cpp are optional. To check or install dependencies on their own: `perl scripts/jawnos_deps.pl`.

## Status

Under active development and changing daily; expect rough edges in the newest apps. It ships sixteen interface languages, fifteen colour schemes in light and dark cuts, seventeen selectable icon sets and an in-app guide that explains every topic. Screenshots and current builds are at [jawnos.ca](https://jawnos.ca); every commit is recorded in [`docs/CHANGELOG.md`](docs/CHANGELOG.md).

## License

BSD 2-Clause. See [LICENSE](LICENSE). Bundled third-party components and their licences are listed in [`docs/THIRD-PARTY.md`](docs/THIRD-PARTY.md).
