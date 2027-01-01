# Ferwerda Charm roadmap

Status: seed, 2026-12-24 · updated 2026-12-27 (Slices 1-6 and the Oracle follow-up landed)
Source: docs/ferwerda-charm-roadmap.md
Claim: 00000020 / `ferwerda-charm`

## The standard

“The Ferwerda Charm” is the house quality bar: software that is private by default,
human, dry and a little irreverent without being offensive, visually confident rather
than grey and generic, restrained about help text, and willing to keep the unique,
hand-drawn, ingenious parts that make JawnOS unmistakably the house.

The qualities are equal as values, but they are not equal as automated gates. Privacy,
broken journeys, failed requests and inaccessible controls are deterministic blockers
or near-blockers. Help density, color/flatness, voice and copy drift should warn, feed a
baseline score, and only block new regressions after calibration. Ingenuity, hand-drawn
assets and signature remote-media/peer-library surfaces are protected exemplars and
review material, not a per-commit “be clever” checkbox.

Today `scripts/taste_gate.pl` has one hard source rule, `no-private-in-suggestions`, and
`qa/lib/Oracle.pm` has eight warn-level UI rules. Warnings are easy to miss. The first
product slice is therefore a visible review and feedback loop, not another invisible
audit.

## Charm rules

The promoted rules a landing blocks on (`scripts/charm_gate.pl`), stated as the house
standard:

- **error copy is a person, not a form** — `no-flat-error-copy` and
  `no-corporate-error-copy`: a changed user-facing string says what happened and what
  to do next; never a bare failure or a corporate apology. The rest of the voice
  corpus stays advisory in `scripts/voice_charm_eval.pl`.
- **delete is armed, not a dialog** — `delete-armed-not-dialog`: a delete button never
  opens a dialog box. The first press arms it — it turns red (`.jawnos_armed` in
  `public/css/manager.css`), its label says `Press again to delete`, and `aria-pressed`
  is set — and the second press inside 2.4 s is the confirm (`jawnosArmDelete` and
  `jawnosDisarmDelete` in `public/js/manager/dialog.js`). Escape, a blur, the timeout
  or another armed button disarms it; a disabled button never arms; Enter/Space work
  on any element; a refused request disarms and keeps the row. The armed state is
  never colour-only and the button's original text and aria-label come back. The
  dialog stays for questions that need an answer (a rename, a password, a real
  choice); a delete is two beats of the same button, the same on the phone, the
  desktop and a browser.
- **zoomed text stays in its box** — `zoom-line-height-unitless` and
  `zoom-fixed-height-text`: text that scales with a zoomed or theme-text-scaled
  window (Display -> Zoom, Ctrl+Shift+plus/minus, Accessibility -> Text size)
  reflows inside its container instead of hanging out of a pill, button or row.
  Never pin a line box with a pixel `line-height` (use a unitless 1.2-1.4 or
  `normal`), never pin a text-bearing control with a pixel `height` (use
  `min-height` + `padding`, or `height:auto`), and a scrolling flex column keeps
  each row `flex:0 0 auto` so the row cannot shrink below its words. A scrolling
  box uses `max-height` + `overflow:auto`; long text wraps with
  `overflow-wrap:anywhere` and flex children carry `min-width:0`. Truncation is
  allowed only with `text-overflow:ellipsis` plus a `title`/`hint` (or
  `aria-label`) carrying the full words. The owner's IDE Message modal thread
  pills were the reported breach: the conversation rows shrank in the scrolling
  flex column and their text hung out the bottom at zoom; fixed in
  `templates/ide.html.ep` and pinned by `t/2371-zoom-reflow-charm.t`.

## Slice 1 — Charter and board seed

Goal: write the shared rubric and put the epic and slices on the persistent job board.

- [x] Define the Ferwerda Charm categories, positive/negative examples, voice boundary
      and enforcement weights in this document.
- [x] Post the parent roadmap job and seed child slice jobs with
      `scripts/roadmap_slices.pl`.
- [x] Keep the seed prose-only; no landing-gate behavior changes in this slice.

Exit:

- `docs/ferwerda-charm-roadmap.md` exists with the charm rubric and slice sections.
- `perl scripts/agent_jobs.pl list --roots --all --json` shows the Ferwerda Charm parent.
- `perl scripts/roadmap_slices.pl --job <id> --doc docs/ferwerda-charm-roadmap.md --dry-run --json`
      reports the slice children, and the non-dry run creates them idempotently.
- No private values, credentials or raw placeholders are added to the tracked doc.

Files: `docs/ferwerda-charm-roadmap.md`.

## Slice 2 — Visible charm review and feedback loop

Goal: make Oracle/taste findings impossible to miss with a notification that opens a
review dialog or window, previews the evidence, and sends the owner’s assessment back to
the owning agent, job or team.

- [x] Reuse the existing Manager notification, websocket, window/modal and route
      patterns; do not create a second notification transport.
- [x] Show the finding rule, route/page, detail, count, screenshot/PPM, generated icon,
      text or image artifact, and a link back to the report/job/claim.
- [x] Provide an assessment input: charm / not charm / false positive, a short reason,
      and optionally “send to agent team”. Keep the joke/feedback kind and actionable.
- [x] Persist feedback against a finding fingerprint (`route`, `rule`, artifact hash,
      report time) and deliver it through the existing claim-message or job APIs. Do not
      modify `scripts/agent_claim.pl`, `scripts/agent_jobs.pl`,
      `lib/JawnOS/Domain/AgentTeams.pm` or `lib/JawnOS/Domain/ClaimMessages.pm` in this
      slice; consume their existing CLI/APIs.
- [x] Add route/JS/domain tests and update the app help topic and translation keys for
      any new visible words.

Exit:

- A charm finding or QA report can raise a notification; its action opens a review
  surface.
- Text, image/icon and screenshot evidence previews without exposing ticket secrets or
  private paths.
- Submitting an assessment stores it and delivers it to the owning claim/job/thread; the
  agent can read it through the normal inbox/job/thread flow.
- Scoped tests pass for the new route, domain store and JS; UI words have help/translation
  coverage.

Likely files: `public/js/manager/charm_review.js`,
`lib/JawnOS/Controller/manager_intelligence.pm`,
`lib/JawnOS/Routes/manager_intelligence.pm`,
`lib/JawnOS/Domain/Charm.pm`, `lib/JawnOS/Domain/Loader.pm`,
`t/2168-ferwerda-charm-feedback.t`; plus the existing dialog/websocket patterns mapped before edit. The review reuses `public/js/manager/dialog.js`, the `server` websocket rail and the intelligence claims routes; it does not edit agent-teams, claim or job engines. The live trigger is `action_92023` / `POST /manager/intelligence/claims/charm/notify`, which validates one finding and pushes `{ charm_review => $finding }`; `public/js/manager/websocket/01_message_handler.js` re-emits that frame as `charm:review`, and `public/js/manager/charm_review.js` opens the review dialog. QA/Oracle producers and report pages call the notify route/helper when they have a finding; isolated test/CI runs do not pop the live Manager.

Verify: `perl scripts/tests_for.pl --paths public/js/manager/charm_review.js,lib/JawnOS/Domain/Charm.pm --run`
after the files exist, then the returned scoped test command.

## Slice 3 — Oracle charm facts: restraint, color and evidence

Goal: add warn-only Oracle facts and rules for the two clearest “not charm” examples:
verbose help around every control and grey/colorless generic UI.

- [x] Add optional probe facts for per-control accessible name, placeholder, title,
      description/help text, duplicated label/help strings, and help-text density.
- [x] Add optional palette facts: computed background/text/border/accent colors, neutral
      ratio, saturation/hue distribution, contrast pairs and focus-visible styling.
- [x] Add `copy_help_bloat` and `visual_flat_palette` Oracle findings. Missing facts from
      an engine must be “no finding”, not a failure; jawn-web parity can follow.
- [x] Include evidence in findings: selector/element, rectangle, screenshot/PPM or report
      reference, and a short remediation hint.
- [x] Extend clean/dirty Oracle fixtures and `qa/ui/NOTES.md`.

Exit:

- A dirty fixture with repeated long help/descriptions and a neutral palette yields the
  new findings; the existing clean report still has zero findings.
- Chromium and Qt probes emit the facts where their engines support them; jawn-web
  missing optional keys does not break `t/2154` or `t/2156`.
- `qa/lib/Oracle.pm` remains the single judge; probes emit data rather than copying
  thresholds.

Likely files: `qa/lib/Oracle.pm`, `qa/ui/probe.js`, `qa/ui/webkit_probe.py`,
`qa/ui/NOTES.md`, `t/2154-jawn-oracle.t`, `t/2156-jawn-oracle-parity.t`.

Verify: `perl scripts/tests_for.pl --paths qa/lib/Oracle.pm,qa/ui/probe.js,qa/ui/webkit_probe.py,t/2154-jawn-oracle.t,t/2156-jawn-oracle-parity.t --run`.

As built 2026-12-25: `qa/ui/probe.js` and `qa/ui/webkit_probe.py` emit optional
`help` (`controls` with selector/rect/name/placeholder/title/description, help
density and duplicate label/help counts) and `palette` (`colors` with
saturation/hue, neutral ratio, background/text/border/accent, contrast pairs
and `focusVisible`) facts. `Oracle::judge` turns them into the warn-level
`copy_help_bloat` and `visual_flat_palette` findings with a remediation hint
and evidence (selector, rectangle, screenshot/report reference, palette
colours); missing keys are no finding, so jawn-web still joins parity.
`qa/ui/oracle_parity.pl` adds the `charm` fixture (clean/dirty carry an accent
palette so their original verdicts are unchanged); `t/2154` and `t/2156`
cover the findings and real-engine charm parity.

## Slice 4 — House voice and irreverent error/docs corpus

Goal: stop AI-assisted professionalism from sanding down the dry, sarcastic, human voice.
Humor must be aimed at the machine, confusion or situation — never at identity, speech,
ability, accent or knowledge — and every error still says what happened and what to do next.

- [x] Inventory high-value fallbacks: misunderstood prompt, no usable speech, no model
      selected, remote machine offline/error, timeout, permission denied and playback
      failure. Start from `public/js/manager/embedded/06_prompt_calibration.js` and
      `lib/JawnOS/Manager/Part28.pm`; use the locator for Guide/Say/chat fallbacks.
- [x] Add a curated voice corpus and advisory evaluation with labels such as
      `voice_flat`, `voice_corporate`, `voice_verbose`, `voice_cruel`, `voice_on_brand`.
      Do not make sarcasm a brittle blocking regex.
- [x] If “You’re just mumbling” is canonical, pin it only for garbled/no usable speech
      with a retry or text path; do not use it for accent, stutter or repeated
      misunderstanding.
- [x] Update user-facing help/docs where the voice or behavior changes; keep core labels
      translatable.

Exit:

- Key fallback moments either use house voice or carry an accepted reason.
- The advisory voice eval distinguishes flat/corporate/verbose/cruel copy from on-brand
  dry irreverence without requiring a joke in every message.
- Tests pin canonical lines/helpers and docs/help topics are current.

Likely files: voice call sites under `public/js/`, `lib/JawnOS/Manager/`,
`lib/JawnOS/Domain/`; voice corpus/eval scripts and tests added by this slice. Expand the
claim before editing existing Guide/JS files.

Verify: `perl scripts/tests_for.pl --paths <changed voice files and tests> --run`.

As built 2026-12-25: `qa/voice/voice_corpus.json` holds 20 curated lines across
`voice_flat`, `voice_corporate`, `voice_verbose`, `voice_cruel` and
`voice_on_brand`; `scripts/voice_charm_eval.pl` scores them from transparent
features (generic failure wording, apology/corporate phrasing, jargon, ritual
padding, length, insult, specific issue + next step) and is advisory only -
a mismatch reports and never exits non-zero or gates a landing.
`qa/voice/fallback_inventory.json` records each high-value moment's file,
symbol, disposition and copy (`house_voice` or `accepted`). The canonical
no-speech line `help_voice_no_speech_line` (`manager_help.pm`) and its browser
mirror `helpVoiceNoSpeechLine` (`02_converse_coding_wiring.js`) are used only
for an empty/no-word clip, always with retry and text paths, never for accent,
stutter or repeated misunderstanding. The pin editor, Guide listen and Music
voice paths carry the house copy, the Guide help topic explains the line's
limits, and `docs/house-voice.md` holds the boundary, corpus, evaluator and
inventory. Tests: `t/2172-house-voice.t`, `t/751`, `t/753`, `t/660`, `t/661`.

## Slice 5 — Baseline score, debt and burn-down

Goal: record warn findings as a baseline so old debt does not block the tree while new
regressions are visible, scored and eventually promotable.

- [x] Add a per-route/rule baseline store with count, evidence, first seen, accepted
      reason, expiry and finding fingerprint.
- [x] Add a comparator/report script, initially advisory: new finding, accepted baseline,
      fixed finding, charm debt and trend/score. Never auto-accept new findings; baseline
      updates are explicit and reviewed.
- [x] Feed baseline/new status into the Slice 2 review dialog and job/claim feedback.
- [x] Add tests for add/update/expire/fingerprint behavior and JSON report shape.

Exit:

- The report distinguishes new violations from accepted baseline debt and fixed findings.
- Baseline JSON is explicit, reviewable and has no blank/permanent reasons without expiry
  or owner context.
- The review dialog can show why an old finding was accepted and when it expires.

Likely files: `scripts/charm_baseline.pl`, `qa/ui/charm_baseline.json`,
`lib/JawnOS/Domain/Charm.pm`, `public/js/manager/charm_*.js`, `t/*charm*.t`,
`qa/ui/NOTES.md`.

Verify: `perl scripts/tests_for.pl --paths scripts/charm_baseline.pl,lib/JawnOS/Domain/Charm.pm --run`.

As built 2026-12-25: `qa/ui/charm_baseline.json` is the reviewed per-route/rule
store (fingerprint, route, rule, count, evidence, first_seen, updated,
accepted_reason, owner, expires; a blank reason, impossible date or silent
permanent row is refused and an update keeps first_seen).
`scripts/charm_baseline.pl` is the only writer (`add`, `update`, `list`,
`check`, `compare`). `compare` is advisory: it reports `new`, `accepted_baseline`
(with reason and expiry), `fixed` and `expired`, totals `charm_violations`,
computes `score = 100 - 10 * new_count - 2 * accepted_count` (clamped 0..100) and
a trend against the unexpired baseline, never writes the baseline and never
auto-accepts a new finding. `charm_review.js` shows the baseline status,
accepted reason and expiry; the feedback route passes them and
`charm_feedback_message_text` includes `Baseline: ...` and `Baseline reason:`,
and the notify payload carries the baseline fields. Tests:
`t/2174-charm-baseline.t` and `t/2168-ferwerda-charm-feedback.t`.

## Slice 6 — Promotion, landing wiring and docs

Goal: after calibration, promote stable charm rules from warn-only to blocking for new or
changed violations, with old baseline findings accepted and burned down.

- [x] Add or extend the landing comparator used by `scripts/land_enqueue.pl`,
      `scripts/land_coordinator.pl` and `scripts/agent_land.pl`; keep the fast source gate
      separate from browser/UI oracle runs unless existing wiring says otherwise.
- [x] Refusals must name file/route, line/rule, evidence and the review/acceptance path.
- [x] Update `docs/AGENTS-concurrency.md`, `qa/ui/NOTES.md`, help topics and tests in the
      same change. Coordinate with claim 00000018 / agent-teams job 00000031 before editing
      shared landing, claim-message or concurrency docs.
- [x] Run the scoped gate and the landing/release tier required by the repo.

Exit:

- Promoted rules block only new/changed violations; accepted baseline entries remain
  explicit and expiring.
- Docs and tests describe the warn → baseline → block lifecycle and the visible feedback
  loop.
- `perl scripts/tests_for.pl --staged --run` and the relevant landing gate pass.

Likely files: `scripts/taste_gate.pl` or a dedicated charm gate,
`scripts/land_enqueue.pl`, `scripts/land_coordinator.pl`, `scripts/agent_land.pl`,
`docs/AGENTS-concurrency.md`, `qa/ui/NOTES.md`, `t/2157-jawn-oracle-taste.t`.

As built 2026-12-25: `scripts/charm_gate.pl` is the dedicated landing comparator,
wired into `land_enqueue.pl` preflight, `land_coordinator.pl` integration and
`agent_land.pl` before its suite (after the taste gate). It is a fast source
check only and never starts a browser or UI oracle probe. Promoted blocking rules
are the stable error-copy rules `no-flat-error-copy` and
`no-corporate-error-copy`; they judge new/changed lines only, compare against
`qa/ui/charm_baseline.json` through `subs::charm_baseline_compare`, and refuse
only `new` (uncovered, excess or expired) findings. A refusal names file/route,
line/rule, evidence and the acceptance path (`scripts/charm_baseline.pl`
add/update, reviewed in the charm dialog); accepted entries pass with their
reason, owner and expiry. `--findings FILE` judges an existing Oracle report
with the same baseline without launching a probe. Humor, sarcasm and the rest of
the Slice 4 voice corpus stay advisory in `scripts/voice_charm_eval.pl`. Docs,
the IDE Claims help topic and tests describe the warn -> baseline -> block
lifecycle. Tests: `t/2175-charm-gate.t`, `t/2157-jawn-oracle-taste.t`.

## Oracle follow-up slices — 2026-12-27

Goal: close the five gaps left after Slice 6.

- [x] Slice 7 — jawn-web charm facts: `engine/crates/jawn-web/examples/oracle_probe.rs`
      emits the optional `help` and `palette` facts (help density, duplicates,
      computed colours, contrast pairs, focus-visible) from jawn-web's computed
      styles and layout; the charm parity fixture now includes jawn-web and all
      three engines agree.
- [x] Slice 8 — Contrast and focus rules: `qa/lib/Oracle.pm` adds warn-level
      `low_contrast` (from the probes' contrast pairs) and `focus_not_visible`
      (explicit no `:focus-visible`), with remediation, evidence and fixture
      coverage.
- [x] Slice 9 — All-engine and live-route baselines: `qa/ui/oracle_baselines.pl
      --engine chromium|qtwebengine` records/checks
      `qa/ui/baselines/chromium.json` and `qtwebengine.json`; `--url` judges a
      live page; jawn-web keeps `jawn-web.json` (clean/dirty/charm/ui-clock).
- [x] Slice 10 — Opt-in charm review notification: `Oracle::notify_findings`
      POSTs findings to `/manager/intelligence/claims/charm/notify`, wired to
      `--notify-url`/`--notify-cookie` (or `JAWNOS_ORACLE_NOTIFY_URL`/
      `JAWNOS_ORACLE_NOTIFY_COOKIE`) in `oracle_parity.pl`,
      `oracle_baselines.pl` and `qa/run.pl`; no URL means nothing is sent.
- [x] Slice 11 — Promoted report rules and burn-down: `scripts/charm_gate.pl`
      names `visual_flat_palette`, `copy_help_bloat`, `low_contrast` and
      `focus_not_visible` as promoted report rules, accepts the
      `oracle_baselines.pl` pages shape, and blocks new findings against the
      expiring baseline.

## Modal bound (owner rule, 2027-01-01)

A modal never exceeds the WebUI: the overlay is the padded box it lives in (the
viewport, or a zoomed/transformed window), so its card fits 100% of that box
(`max-width:100%; max-height:100%`) and the content scrolls inside. A zoomed IDE
used to cut the Message modal's top and bottom off because the card sized itself
to `100vh`, which is the unzoomed viewport rather than the overlay's box. The
rule is written into `templates/ide.html.ep` above the IDE overlays (Message,
Report, job detail) and pinned by `t/2248-person-messages.t`.

## Zoom reflow (owner rule, 2027-01-01)

Zoomed text stays in its box. When the window is zoomed (Display -> Zoom, the
per-window Ctrl+Shift+plus/minus, or Accessibility -> Text size) words scale with
it: the container grows with them or scrolls, never cuts them off or drops them
below its border. The gate blocks new pixel `line-height` values
(`zoom-line-height-unitless`) and new pixel `height` values on text-bearing
controls (`zoom-fixed-height-text`), and judges changed `.css` files as well as
`.ep`, `.js` and `.pl` sources. The fix pattern is reflow, don't clip: unitless
`line-height`, `min-height` + `padding` instead of `height`, `flex:0 0 auto` on
rows inside a scrolling flex column, `max-height` + `overflow:auto` on scrolling
boxes, `min-width:0` + `overflow-wrap:anywhere` on flex text children, and
ellipsis only with a `title`/`hint` carrying the full text. Legacy violations
stay in `qa/ui/charm_baseline.json` with an expiry like every other charm rule.

As built 2026-12-27: `oracle_probe.rs` emits `help` and `palette` facts so
jawn-web matches Chromium and Qt WebEngine on the `charm` parity fixture
(`t/2156` now runs jawn-web there too); `Oracle::judge` adds `low_contrast`
and `focus_not_visible` (`t/2154`); `oracle_baselines.pl` records/checks
per-engine baselines and `--url` pages, with tracked `chromium.json` and
`qtwebengine.json` alongside `jawn-web.json` (`t/2207`); `Oracle::notify_findings`
posts to the live charm route behind `--notify-url` and is wired into the
parity/baselines/QA runners, tested over loopback by `t/2211-oracle-notify.t`;
`charm_gate.pl` lists the promoted report rules and reads `oracle_baselines.pl`
reports (`t/2175`).

## Rule performance (owner task, 2027-01-01)

The promoted rule list is meant to grow toward a thousand rules, and the landing
gate must stay under three seconds there. `scripts/charm_gate.pl` therefore does
not test every rule against every changed line:

- **Anchors.** A rule may carry `anchors => [...]`: lowercase literal words or
  phrases, at least one of which MUST occur (case-insensitively) in a line
  whenever the pattern can match. `build_rule_index` maps each anchor's longest
  word to the rules that name it; a changed line is tokenised into its lowered
  words and only the handful of candidate rules whose words it contains are run
  (then the anchor substring, then the pattern). Give anchors the pattern always
  requires: an anchor that is only sometimes required would hide matches, while
  an extra one only costs work. A rule with no anchors still runs on every line
  (slower) and is reported that way by the gate's own notes.
- **Class.** A rule may carry `class => ['js']` (also `css`, `perl`, `ep`), so a
  line only meets rules for its own file family: `delete-armed-not-dialog` is js
  + ep and the zoom rules are css + ep + js.
- **One diff.** The changed lines of the whole change set come from one
  `git diff --unified=0 --no-renames` per mode instead of one git child per
  changed path; a path the batch does not name (an untracked file, a quoted
  path) falls back to its own diff, so the answer never depends on the parse.
- **Rule packs.** `--rules FILE.json` loads extra promoted rules (rule, pattern,
  flags, anchors, class, detail, fix) so a rule family can grow without editing
  the script; a bad pack exits 2 with the reason.
- **Budget.** `t/2369-charm-gate-speed.t` builds a 1000-rule pack and a 40-file /
  200-line change and fails if the run takes 3 s or more (it is about 0.25 s).
  Small lists (24 rules or fewer) keep the plain direct loop; both paths give the
  same answer.

## Taskbar clear (owner rule, 2027-01-01)

Nothing covers the taskbar unless it is set to autohide. A modal or overlay
stops at the bar's edge: the IDE overlays inset to
`var(--taskbar_top_h, 0px) 0 var(--taskbar_bottom_h, 0px) 0` (the vars are set
by `public/js/manager/taskbar.js` from the bar's edge and height, 0 on the
edges it does not stand on), so the bar stays visible and pressable while a
modal is open. An autohide bar still reserves its revealed height, which only
makes the modal slightly smaller. Pinned in `templates/ide.html.ep` (the
Message, Report and Claims-detail overlays and the open-team backdrop) and by
`t/2248-person-messages.t`.
