# Notification sound credits

The notification library is the folder `public/sounds/notifications/`. Any audio
file in it is offered by the Configure notification picker, the Clock alarm
picker, and the Phone ringtone picker, so adding a sound is just copying a file.
Supported extensions: `mp3 ogg oga wav m4a aac opus flac`.

## Vetted free sources

| Source | License to use | Notes |
| --- | --- | --- |
| [freesound.org](https://freesound.org/) | CC0 filter | Search with the CC0 filter on, then confirm the sound page; the same query can return CC-BY entries. |
| [Mixkit](https://mixkit.co/free-sound-effects/) | Mixkit Free License | Free for personal and commercial use; no attribution required, but it may not be redistributed as a standalone sound. |
| [Pixabay Audio](https://pixabay.com/sound-effects/) | Pixabay Content License | Free for personal and commercial use; check the individual page, since some uploads carry extra terms. |
| [Kenney](https://kenney.nl/assets?q=audio) | CC0 | Game audio packs, public domain; no attribution required. |
| [OpenGameArt](https://opengameart.org/) | CC0 filter | Filter to CC0 and confirm each entry; many results are CC-BY-SA or GPL instead. |

For every sound added, record its name, source URL, license, and any required
attribution below.

## Generated sounds in this tree

These four are original tones synthesized for this project. They are released
under **CC0 1.0** (public domain); they contain no third-party samples and need
no attribution. All are mono, 44.1 kHz, MP3 (libmp3lame, 96 kbit/s), and short
enough for a notification:

| File | Character | Length |
| --- | --- | --- |
| `bell.mp3` | Decaying bell partials (C5, C6, G6) | 1.6 s |
| `marimba.mp3` | Wooden mallet (A4, E6, A6) | 1.0 s |
| `soft-pulse.mp3` | Pulsing D5 with a slow swell | 1.3 s |
| `tri-tone.mp3` | Rising C5–E5–G5 triad | 0.84 s |

They were generated with `ffmpeg` and `sox` (both are optional; see the drop-in
steps below). The three decaying tones come from `aevalsrc` expressions, for
example:

```sh
ffmpeg -f lavfi -i 'aevalsrc=0.45*(1-exp(-t*3000))*exp(-2.2*t)*(sin(2*PI*523.25*t)+0.45*sin(2*PI*1046.5*t)+0.25*sin(2*PI*1567.98*t)):s=44100:d=1.6' \
	-ac 1 -c:a libmp3lame -b:a 96k public/sounds/notifications/bell.mp3
```

`tri-tone.mp3` is three `sox synth` notes (0.26 s C5, 0.26 s E5, 0.28 s G5, each
faded in and out) concatenated with `sox` and encoded with `ffmpeg`.

## Adding a sound

1. Pick a file whose license is recorded above.
2. Copy it into `public/sounds/notifications/` with a descriptive lowercase name,
   e.g. `public/sounds/notifications/wood-block.ogg`.
3. Nothing else is wired: `subs::clock_sounds()` lists the folder on each
   request, so every picker sees it immediately. No restart is needed.
4. Add a row to this file naming the sound, its source, its license, and the
   attribution the license requires.
5. Prefer 0.5–2 s, mono, and a small file. Very large uploads are refused by the
   Configure sound upload (12 MB).
