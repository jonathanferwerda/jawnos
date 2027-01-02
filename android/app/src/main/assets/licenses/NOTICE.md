# JawnOS app — licenses and notices

The JawnOS Android host app's own source is distributed under the BSD 2-Clause
License (see `BSD-2-Clause.txt`). The app lives at `android/` in
https://github.com/jonathanferwerda/jawnos; the app's `versionName` names the
release whose sources match this APK.

## Components in this APK

- `jawnos-shared` — BSD-2-Clause; its notices are in the source repository.
- AndroidX, Guava, Markwon and android-smsmms — Apache-2.0; their notices are
  carried by those projects.
- Google Play services code scanner — Google's own terms, not GPL.
- libtailscale — BSD-3-Clause.
- tinyasr (https://github.com/dkaraush/tinyasr) — Apache-2.0; linked into the APK as
  `libjawn_tinyasr.so` for offline dictation (the app's Dictation card). Its language
  packs are downloaded by the person into the app's private storage and keep the
  project's own notices. The app's JNI bridge (`scripts/tinyasr_jni.c`) is the app's
  own BSD-2-Clause code.
- Runtime executables staged as `jniLibs` (when present): `piper1-gpl` and
  `espeak-ng` are GPL-3.0-or-later (see `GPL-3.0.txt`), glibc is
  LGPL-2.1-or-later, and the GCC runtime libraries are GPL-3.0-or-later WITH
  GCC-runtime-library-exception-3.1. These are separate programs aggregated
  with the app and do not change the app's licence. Their source is named in
  the release manifest and at https://github.com/OHF-Voice/piper1-gpl (v1.9.2),
  https://github.com/espeak-ng/espeak-ng (1.52.0) and
  https://packages.termux.dev/apt/termux-glibc/.

## The runtime archive (downloaded on first run)

The app does not bundle the runtime archive. It downloads the archive pinned in
`assets/jawnrt.json`, verifies its sha256, and unpacks it. That archive is
built from Termux packages and carries its own licenses, including:

- perl (Artistic-1.0 or GPL), openssl (Apache-2.0), sqlite3 (public domain),
  curl (curl license), OpenSSH (BSD), zip (Info-ZIP), xz (public domain),
  zstd (BSD), ImageMagick (ImageMagick license), ffmpeg (LGPL-2.1-or-later, or
  GPL if the build enables GPL-only codecs — see the Termux recipe)
- bash, coreutils, findutils, sed, grep, gawk and rsync — GPL-3.0
- git — GPL-2.0-only

Those are separate programs aggregated in the archive; they do not change the
license of this app. Their source is the Termux-packages recipe and the
upstream releases for the versions named in `releases/jawnrt.json`:
https://github.com/termux/termux-packages

The full GPL-3.0 text is `GPL-3.0.txt`; the Apache-2.0 text is
`Apache-2.0.txt`; the BSD 2-Clause text is `BSD-2-Clause.txt`.
