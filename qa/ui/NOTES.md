# Opening probe

`open_probe.js` is the tile's regression check: it signs in with a ticket, clears
the desk, then opens a row of apps through `appWindowOpener` (the function the
start menu calls) and reads back the `tile` slot each window took. A `--reload`
in the app list reloads the page after the 10s heartbeat has saved the layout,
so the restore path is exercised before the remaining apps open.

```sh
node qa/ui/open_probe.js .shots/ticket.txt notes,clock,weather,power,sound,network,help
node qa/ui/open_probe.js .shots/ticket.txt notes,clock,--reload,power,sound
```

The ticket file holds the full `https://127.0.0.1:3000/box_office/...` URL. The
probe exits non-zero on a duplicate slot, a missing slot, a window that never
opened, or a page exception; it closes what it opened so the desk is clean.
`OPEN_PROBE_PORT`, `CHROMIUM` and `OPEN_PROBE_SETTLE` override its port, browser
and per-open wait. It is a regression probe, not part of the nightly sweep.

# Qt WebEngine probe — the real-engine check

`webkit_probe.py` loads the QA manager in **Qt WebEngine** (PySide6), the
engine the desktop app uses. The file keeps its old name so the QA commands,
`Ui.pm` and `t/64` keep working; the engine value in the report is
`qtwebengine`.

The QA instance serves HTTPS with a self-signed certificate, so the probe has
to accept that certificate before the page will load. Qt exposes it through the
page's `certificateError` signal; the handler accepts only an overridable
certificate (the house's own), and Qt then retries the load itself. The old
WebKit reload dance, with its host-keyed `allow_tls_certificate_for_host` and
delayed reload, is gone with the view it belonged to.

## The report

The probe writes the same JSON keys the harness already judges: `title`, `url`,
`hasMenu`, `buttons`, `unlabeled`, `inputs`, `unlabeledInputs`, `imgsNoAlt`,
`smallTargets`, `overflow`, `nodes`, `budgetLight`, plus `engine`, `load`,
`errors` and `events`. It also grabs a PNG of the page to
`<outdir>/shots/<page>.png` and names it in `screenshot`, beside the Chromium
probe's screenshots.

A timeout carries a `reason` and the last ten signals (`events`), which `Ui.pm`
folds into one line, so the next failure names itself.

## Per-run profile

Qt WebEngine keeps its profile under `XDG_DATA_HOME`/`XDG_CACHE_HOME`, and a
service worker or cookie from one run can follow the next onto the same
loopback origin. `Ui.pm` points those variables at a fresh
`results/ui/qtwebengine-profile/` per run — the same isolation Chromium gets
from `--user-data-dir=results/ui/chrome`.

## Validate

```sh
perl qa/run.pl --layers l3
```

Expect no `warn qtwebengine`, and `results/ui/qtwebengine.json` with the real
`https://127.0.0.1:<port>/manager` URL and `"hasMenu": true`. The probe needs
`xvfb-run` and `python3` with **PySide6 Qt WebEngine**. It sets
`QT_QPA_PLATFORMTHEME=generic` so a GTK desktop cannot pull `libgtk` into the
probe process.

# Frame probe — is the view actually smooth?

`frames.py` measures the real Qt WebEngine view instead of guessing at it. It
loads a page in the desktop engine, samples `requestAnimationFrame` intervals,
and reports per scenario: the display's cadence (the median interval), p50/p95/
p99 and the longest frame, frames later than 1.5 cadences, frames dropped
against that cadence, Long Task time and — where the engine has it — Long
Animation Frame time in style/layout. `frames.js` is the page side; it is also
pasteable into the running Manager's console (`jawnosFrames.run('idle')`).

```sh
python3 qa/ui/frames.py                                   # the real card
python3 qa/ui/frames.py --url https://127.0.0.1:3001/manager
python3 qa/ui/frames.py --scenario idle,scrollpage
python3 qa/ui/frames.py --software --no-sandbox           # headless CI, under xvfb
python3 qa/ui/frames.py --video /tmp/clip.mp4             # adds the video scenario
```

The graphics environment is the shell's own: the driver asks
`jawnos_desktop.gpu.prepare_env`, so `~/.config/jawnos/qt.env` and the real
environment apply, and the report names the renderer that painted. `--software`
forces the software path.

## Reading it

- `idle` is the floor: its `periodMs` is what the display is really doing. A
  measured scenario passes `busy` only if it is worse than `idle` on both p95 and
  late% — otherwise the run exits 1.
- `transform`, `opacity` are compositor work; `shadow`, `border`, `width`,
  `blur` are main-thread work. They are animated across a 36-tile grid because a
  single box is cheap enough that every property looks free.
- rAF intervals are main-thread frame production. They see a stalled thread and
  a missed BeginFrame; they do **not** see compositor-thread time, so a smooth
  main thread over a starved GPU still reads as 60 fps. `longTaskMs` and
  `loafStyleLayoutMs` are what separate those cases.
- `drag` drives the app's own soft-sheet drag rather than a copy of it, so it
  needs the app's code: `--inject public/js/jquery.js --inject
  public/js/manager/windows/05_effects.js --effects medium`. It reports
  `transformWrites`, the frames the spring actually wrote -- 0 means reduced
  motion or effects off, and a clean 60 fps would then mean nothing.
- The `page:` line says what was actually loaded -- host, path prefix, node
  count, how many elements scroll, and whether `loadFinished` said ok. A
  `scrollpage` on a page with no scroll range is reported as skipped: the
  Manager's desk is a canvas of windows, and a zero-range scroll at 60 fps would
  be the probe lying.
- The report redacts the URL to scheme and host: a ticket URL's query is the
  session token.
- `--hidden` is for DOM checks only: Chromium pauses the animation clock for an
  occluded page, so a hidden run reads as "no result" or an artificially smooth
  one. The probe says so instead of reporting it.
- `--settle` (default 1 s) is the pause after `loadFinished` before sampling.
  Raise it for the live Manager, which keeps opening its saved windows after the
  page loads; measuring that burst is not measuring the desk.
- One 1.5 s window is a sample, not a verdict: the same property can cost
  nothing on a warm run and drop a dozen frames while the box is busy. `--repeat 3`
  keeps each scenario's worst run (worst p95, then worst late%) instead of a
  flattering average; use it before believing a difference.
- `--url` + `scrollpage` is the honest test of a real page; the built-in grid
  answers "how much does this property cost", not "is the Manager smooth".

# jawn-oracle — one judge for every engine

`qa/lib/Oracle.pm` is the shared judge: `Oracle::judge($report)` is a pure
function over the probe report shape and returns warn-level findings
(`console_errors`, `bad_assets`, `failed_requests`, `overflow`,
`unlabeled_controls`, `unlabeled_inputs`, `image_alt`, `small_targets`,
`copy_help_bloat`, `visual_flat_palette`, `low_contrast`, `focus_not_visible`). Each finding carries a
`remediation` hint and, where the rule has one, `evidence` (selector, rect,
screenshot or report reference, palette colours).
`qa/run.pl` l3 uses it for both the Chromium page report and the Qt WebEngine
report, so the two engines are held to the same rules instead of two copies.
The keys every probe emits are `title`, `url`, `hasMenu`, `buttons`,
`unlabeled`, `inputs`, `unlabeledInputs`, `imgsNoAlt`, `smallTargets`,
`overflow`, `nodes`. The Chromium and Qt WebEngine probes also emit optional
`help` facts (per-control selector/rect/name/placeholder/title/description,
help density and duplicate label/help strings) and `palette` facts (computed
colors with saturation/hue, neutral ratio, background/text/border/accent,
contrast pairs and `focusVisible`). The jawn-web probe emits the same optional
`help` and `palette` facts from its computed styles and layout, so all three
engines take part in the charm-fact parity fixture. Missing optional facts are
no finding, so an engine that does not emit them still joins parity.

`engine/crates/jawn-web/examples/oracle_probe.rs` is the jawn-web probe: it
renders an HTML page with jawn-web's own layout and accessibility tree (no
browser or CDP) and prints the same report, plus the laid-out `boxes`, the
accessibility role/name summary, optional `help`/`palette` facts and an
optional PPM frame (`--ppm FILE`):

```sh
cargo run --offline -p jawn-web --example oracle_probe -- page.html --ppm out.ppm
cargo run --offline -p jawn-web --example oracle_probe -- --state state.json
```

`--state` reads one Manager protocol `UiState` line, so the protocol screens
are judged by the same rules without a browser. `perl qa/run.pl --layers l3`
reports the composite verdict.

## Cross-engine parity

`qa/ui/oracle_parity.pl` renders the same fixture page in every available
engine (`jawnweb` via `oracle_probe`, `chromium` via `Ui->probe`, `qtwebengine`
via `Ui->qtwebengine`) and requires one `Oracle::judge` verdict from all of
them. `--fixture clean` must have no findings; `--fixture dirty` must yield
`overflow`, `unlabeled_controls`, `unlabeled_inputs`, `image_alt` and
`small_targets`; `--fixture charm` must yield `copy_help_bloat` and
`visual_flat_palette` from duplicated verbose help and a neutral palette. The
clean and dirty fixtures carry an accent palette so they stay on their original
verdicts; the charm fixture is checked on all three engines (jawn-web, Chromium
and Qt WebEngine). A missing engine is reported as unavailable
and skipped; exit 1 on a disagreement or an engine error.

```sh
perl qa/ui/oracle_parity.pl --fixture dirty --json \
  --expect overflow,unlabeled_controls,unlabeled_inputs,image_alt,small_targets
```

## Charm baseline and advisory comparator (Slice 5)

`qa/ui/charm_baseline.json` is the reviewed baseline for jawn-oracle warn
findings. Each entry carries `fingerprint` (sha256 of route + rule), `route`,
`rule`, `count`, `evidence`, `first_seen`, `updated`, `accepted_reason`, `owner`
and `expires` (YYYY-MM-DD; a permanent row needs owner context). A blank reason,
an impossible date or a silent permanent row is refused, and an update keeps
the original `first_seen`.

`scripts/charm_baseline.pl` is the only writer (`add`, `update`, `list`,
`check`, `compare`):

```sh
perl scripts/charm_baseline.pl add --route /manager --rule visual_flat_palette \
  --count 2 --evidence '100% neutral palette' --reason 'old palette before accent pass' \
  --owner owner --expires 2027-01-31 --today 2026-12-25 --json
perl scripts/charm_baseline.pl compare --findings findings.json --json
```

`compare --findings FILE` is advisory: it never auto-accepts a new finding
and never writes the baseline. It prints `new` (not covered or above the baseline
count), `accepted_baseline` (with the accepted reason and expiry), `fixed`
(baseline count no longer present) and `expired` entries. Expired entries never
accept a finding. `charm_violations` is the current total warn count; `score = 100 - 10 * new_count - 2 * accepted_count`
(clamped 0..100); the trend compares current total with the unexpired baseline count. `--findings` accepts
a bare finding array or an object with `findings`, `routes`, `pages` or
`engines`. The review dialog shows the baseline status, accepted reason and
expiry and sends them with the feedback note, so the owning agent, job or claim
receives `Baseline: ...` and `Baseline reason: ...` in
`charm_feedback_message_text`.

## All-engine and URL baselines

`qa/ui/oracle_baselines.pl --engine jawnweb|chromium|qtwebengine` records and
checks the same fixture set for each engine in a per-engine tracked baseline
(`qa/ui/baselines/jawn-web.json`, `qa/ui/baselines/chromium.json`,
`qa/ui/baselines/qtwebengine.json`; the default path follows `--engine`).
`--url URL` (repeatable) adds a live page for the browser engines, so a real
`/manager` route can be recorded and checked with the same baseline shape.
`--sweep`/`--state` protocol screens remain jawn-web only.

## Opt-in charm review notification

Oracle producers stay silent unless a URL is configured: `--notify-url URL`
(or `JAWNOS_ORACLE_NOTIFY_URL`) makes `qa/ui/oracle_parity.pl`,
`qa/ui/oracle_baselines.pl` and `qa/run.pl` push their findings to
`/manager/intelligence/claims/charm/notify` through `Oracle::notify_findings`
(`--notify-cookie C` or `JAWNOS_ORACLE_NOTIFY_COOKIE` supplies the session
Cookie). Without a URL the helper returns `skipped` and sends nothing, so
isolated tests and CI never pop the live Manager.

## Promotion and landing gate (Slice 6)

`scripts/charm_gate.pl` is the landing comparator the three landing paths run
over the branch's commit range (`land_enqueue.pl` preflight, `land_coordinator.pl`
integration, `agent_land.pl` before its suite). It is a fast source check only
and never starts a browser or UI oracle probe. The promoted blocking source
rules are the stable error-copy rules `no-flat-error-copy` and
`no-corporate-error-copy`; they block only new or changed violations and a
refusal names file/route, line/rule, evidence and the acceptance path
(`scripts/charm_baseline.pl add/update` into `qa/ui/charm_baseline.json`).
Accepted baseline entries pass with their reason, owner and expiry; an expired
entry never accepts a finding, and an update keeps `first_seen`. An existing
Oracle findings or an `oracle_baselines.pl` report can be judged with the same
baseline by `scripts/charm_gate.pl --findings FILE` without launching a
probe. The promoted report rules are `visual_flat_palette`,
`copy_help_bloat`, `low_contrast` and `focus_not_visible`: new ones block until
fixed or accepted in the expiring baseline. Humor, sarcasm
and the rest of the Slice 4 voice corpus stay advisory in
`scripts/voice_charm_eval.pl`, never a blocking regex. The lifecycle is warn ->
review feedback dialog -> reviewed expiring baseline -> promoted source gate at
landing.
