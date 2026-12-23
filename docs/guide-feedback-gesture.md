# Camera gestures on the Guide

The Guide panel (Intelligence) can read nineteen gestures in this browser and
assign each one an action. The gaze, facial-recognition and voice-recognition
controls live in Display → Accessibility (`templates/apps/display.html.ep`). A person who is looking at the Guide's answer can
rate it without reaching for the mouse, wave to wake the Guide, close every
window with a middle finger, or hold a nod or a shake to answer a pending
change yes or no. Everything is recognised locally and nothing is uploaded.

## The panel

`templates/apps/intelligence/guide.html.ep` carries the switches and the
assignment table:

- **Rate answers with a camera gesture** (`#health_guide_camera_feedback`) —
  setting `health / guide_camera_feedback`, **this machine's own** (a machine
  setting in `@gb::machine_setting_pairs`, keyed by signatorial) and off by
  default on every device. When it is on, a fresh verdict bar under an answer opens one
  short rating window (7 s). Bootstrap and layout global:
  `lib/JawnOS/Domain/Desk.pm`, `templates/layouts/manager.html.ep`
  (`window.jawnos_guide_camera_feedback`).
- **Watch for camera gestures** (`#health_guide_gestures_watch`) — setting
  `health / guide_gestures_watch`, likewise this machine's own by
  signatorial (the *bindings* in `__president/guide_gestures` stay
  house-wide), published as
  `window.jawnos_guide_gestures_watch`. Toggling posts
  `POST /manager/intelligence/guide` with
  `{ op: 'guide_gestures_watch', value: 'on'|'off' }` and the reply
  `{ ok, value }` keeps the global and the watch loop in step.
- **Privacy shutter** (`health / camera_shutter`, machine setting, off by
  default) — a software shutter shown as **Privacy shutter** in the Guide
  camera-gestures panel and Display → Accessibility. While on it closes the
  camera and pauses eye tracking and camera gestures even while their switches
  stay on; opening it resumes whichever features are on. Toggling posts
  `{ op: 'camera_shutter', value: 'on'|'off' }` to the guide route and
  broadcasts `cameraShutter` to live pages.
- **The nineteen rows** live in `#health_gesture_rows`, each with a small
  icon graphic (`#health_gesture_icon` span, `aria-hidden`) beside its name.
  Each
  `.health_gesture_row` carries `data-gesture`, `data-action`, `data-text` and
  `data-compiled`, plus a `<select class="health_input guide_gesture_action">`
  (the eight action ids), a
  `<input class="health_input guide_gesture_text" maxlength="300">` and a
  `<button class="health_action guide_gesture_save">Save</button>`. Every row
  carries a **Train** button (`guide_gesture_train`, status in
  `.health_gesture_train_status` beside it): press it, hold the gesture
  through one camera window, and the samples seen become that row's
  personal threshold — confirm floor for the thumbs
  (`jawnosTrainFloor`), finger-extension threshold for the landmark hand
  holds (`ext`, `jawnosTrainExt` over `jawnosFingerRatio`), mouth raise /
  open for Smile/Gasp, pointing radius multiplier for Point_*; Face_Hold
  training only verifies the hold is seen. Stored by
  `guide_gesture_train_floor` / `guide_gesture_train_calib`, bounded
  server-side. While the video engine owns the camera, a training window also
  calls `window.jawnosFaceGate.engineHold(ms)` (`POST /manager/vision/hold`),
  keeping the engine's motion-gated hand pass awake so a held-still gesture
  keeps producing fresh samples; finishing training releases the lease. Saving posts
  `POST /manager/intelligence/gesture` with `{ gesture, action, text }`; the
  reply `{ ok: 1, gesture, action, text, compiled, rows }` updates the row's
  data attributes (and the row list when `rows` is present). For `guide` the
  server runs the typed instruction through the Guide's model and returns the
  compiled JSON action in `compiled`; errors return `{ ok: 0, error }` and are
  shown in `#health_gesture_note` and the status line.
- **The status line** `#health_gesture_status` (beside `#health_eye_status`)
  says when gestures are off, when the camera is watching for a gesture, which
  gesture fired and what happened, or that the camera/model is unavailable.
  While a window has the shared camera open it also names the chosen mode (for
  example `Camera: 1280×720 @ 30 fps`), read from the live video track; the eye
  tracking status line shows the same reading.
  `#health_gesture_note` carries save/compile feedback.
- The help topic (`perl/help/topics_apps.pl`, Intelligence) names every
  control and describes the gestures.

## The gestures

The rows appear in catalog order:

| Gesture id | On screen | How it is derived | Default action |
| --- | --- | --- | --- |
| `Thumb_Up` | Thumbs up | recognizer's built-in `Thumb_Up` label (score floor 0.5, 3-in-a-row confirm at 0.7) | `rate_good` |
| `Thumb_Down` | Thumbs down | recognizer's built-in `Thumb_Down` label | `rate_bad` |
| `Wave` | Wave hello | recognizer's `Open_Palm` label (score >= 0.5) **and** wrist (`landmark 0`) oscillating sideways: 2 direction reversals, amplitude >= 0.10, vertical drift <= 0.08 inside 1.5 s (`jawnosWaveState`) | `wake` |
| `Middle_Finger` | Middle finger | 21 hand landmarks: middle finger (tip 12/PIP 10/MCP 9) extended by distance-to-wrist while index, ring and pinky are not extended; thumb either way (`jawnosHandGesture`) | `close_all` |
| `A_OK` | A-OK | landmarks: thumb tip (4) and index tip (8) within 0.45 hand scale with middle, ring and pinky extended | `none` |
| `Nod` | Nod yes | face-api nose tip (`landmark 30`) normalized in the detection box: >= 2 vertical reversals, amplitude >= 0.05, horizontal range <= 0.06 inside 1.6 s (`jawnosHeadGestureState`) | `yes` |
| `Shake` | Shake head no | the horizontal mirror of `Nod` (x amplitude >= 0.05, y range <= 0.06) | `no` |
| `Peace` | Peace sign | landmarks: index and middle extended, ring and pinky folded, thumb folded; or the recognizer's built-in `Victory` label (score >= 0.5). This is also the two-finger hold. | `none` |
| `Vulcan` | Live long and prosper | landmarks: all four fingers and the thumb extended, with the gap between the middle (12) and ring (16) tips wider than both neighbour gaps and wider than half the hand scale | `none` |
| `Fingers_1` | Hold up 1 finger | landmarks: index only extended, the rest and the thumb folded; or the built-in `Pointing_Up` label | `none` |
| `Fingers_3` | Hold up 3 fingers | landmarks: index, middle and ring extended, pinky and thumb folded | `none` |
| `Fingers_4` | Hold up 4 fingers | landmarks: all four fingers extended, thumb folded | `none` |
| `Fingers_5` | Hold up 5 fingers | a still `Open_Palm` held up: the palm-hold path in `runHandLoop` confirms 6 samples (~1.2 s), so a moving open palm fires `Wave` first | `none` |
| `Smile` | Smile | face-api mouth: corners (48/54) lifted above the top lip (51) by >= 0.07 mouth widths with the mouth partly open, held for 3 face samples (`jawnosFaceExpression`) | `none` |
| `Gasp` | Gasp | face-api mouth: top-to-bottom lip distance (51 to 57) >= 0.38 mouth widths, held for 3 face samples | `none` |
| `Point_Head` | Point at my head | index fingertip (landmark 8) at the top centre of the face box (`jawnosFacePointGesture` over the shared normalized frame from `jawnosFaceFrame`); the pointing hand pattern (`Fingers_1` shape) with the tip at the feature beats the plain count | `none` |
| `Point_Eyes` | Point at my eyes | fingertip at either eye centre (landmarks 36-41 / 42-47 averaged), within 0.26 face widths | `none` |
| `Point_Mouth` | Point at my mouth | fingertip at the mouth centre (48/51/54/57 averaged), within 0.26 face widths | `none` |
| `Face_Hold` | Hold my face in both hands | two hand landmark sets (recognizer now runs `numHands: 2`) whose centroids sit on opposite sides of the face centre inside the expanded face box, fingers up (`jawnosFaceHoldGesture`) | `none` |

Static hand gestures use the 2-in-a-row confirmation state
(`jawnosGestureConfirmState`, 2 samples at >= 0.6 — built-in thumb scores
on a laptop webcam hover around 0.62–0.68, landmark holds pass 0.9 — sampled
every 120 ms; an
empty frame holds the streak instead of breaking it). **Landmark-derived holds
confirm on a fixed landmark score (0.9) from `jawnosHandSample`, not on the
recognizer's top-category score** - that score describes its own label
(often `None` or `Closed_Fist` for a middle finger), and feeding it to the
confirm machine meant derived holds such as `Middle_Finger` almost never
reached the floor and never fired. Built-in labels (`Thumb_Up`, `Thumb_Down`,
`Victory`, `Pointing_Up`) keep their own score. `Wave`, `Nod` and `Shake`
are one-shot events from their motion state machines. Every gesture has a
2.5 s per-gesture cooldown so one movement fires once. The pure helpers are
exported on `window` (`jawnosHandGesture`, `jawnosHandSample`, `jawnosFaceExpression`, `jawnosGestureSaveAction`, `jawnosWaveState`,
`jawnosHeadGestureState`, `jawnosGestureConfirmState`,
`jawnosFeedbackTogglePatch`) and are tested under node.

Recognition is local: MediaPipe Tasks Vision (Gesture Recognizer,
`@mediapipe/tasks-vision@0.10.14`) is vendored under
`public/js/vendor/mediapipe/` (ESM bundle, wasm loaders/binaries and the
`gesture_recognizer.task` float16 v1 model, ~8.4 MB). The bundle is imported
lazily only while a window is open (`runningMode: 'VIDEO'`, two hands, GPU with
CPU fallback). Head landmarks use face-api through
`window.jawnosFaceGate.load()`, called only when a Nod/Shake/Smile/Gasp/Point/Face_Hold binding is not
`none`. A frame is drawn to a small 160 px canvas reused in memory and
discarded after the detection; `detectSingleFace(canvas, { inputSize: 160,
scoreThreshold: 0.4 }).withFaceLandmarks()`. If no face is found the head state
resets quietly.

## Actions

The eight action ids and what they do:

- `none` — do nothing (status notes it).
- `rate_good` / `rate_bad` — press the current/latest verdict bar's own
  `span[verdict="good"|"bad"]` with `.click()`, so the existing page handler
  still posts `/manager/help/feedback`; no bar means the status says no answer
  is waiting. Pressing a verdict ends a rating window early to save battery.
  **Rating override:** while "Rate answers with a camera gesture" is on, a
  fresh verdict bar (each answer, followups included) makes the thumbs rate
  for 7 s (`ratingUntil`, `jawnosRatingOverride`) whatever they are assigned;
  rating clears it at once, and after it expires the thumbs go back to their
  assigned actions. With the switch off there is no override.
- `wake` — wake the Guide: `thejawnCompanionConverse()` if available, else
  `jawnConversationWake()` when a Help window exists, else `assistantOpen()` +
  `assistantConversationOn(panel)` + `assistantConversationListen(panel)`.
- `close_all` — calls `window.close_all()` (the renamed former `fuck_you()`;
  `fuck_you()` remains as a delegating shim and the `.fuck_you` click handler
  keeps working). `close_all()` closes every window through each app's own
  close path and posts `/manager/close_all`.
- `yes` / `no` — answer a held change: click a visible
  `.help_pending_confirm` / `.help_pending_cancel` if present, else a visible
  `.assistant_staged_approve` / `.assistant_staged_delete`, else
  `GET /manager/help/pending` and POST the first action's id to
  `/manager/help/pending/confirm` or `/cancel`. Status "Confirmed." /
  "Cancelled." or "Nothing is waiting for a yes."
- `guide` — parse the binding's `compiled` JSON action. `action: 'say'` shows
  its `text` in the status line; any other action calls the browser executor
  `helpDoAction(action, cb)` when available and shows the friendly/observed
  result (bounded). The saved instruction text is never executed as
  JavaScript. Typed text beside the *untouched* picker saves as this action:
  the browser Save (`jawnosGestureSaveAction`) switches the row to `guide`
  when the text box is non-empty and the picker still holds the action the
  row loaded with, and the server compiles it through the model — a
  compile is a model call, so the same instruction can land on different
  verbs (`close_windows` one save, `screen_context` the next); the save
  note now names the compiled action (`Saved as close_windows.`).
  Typing a built-in action's exact on-screen name instead
  (`jawnosGestureBuiltinForText`, e.g. "close all windows") chooses that
  built-in deterministically, no compile. Blanking the text of a guide row
  clears it to `none` (a guide save with no instruction is refused
  server-side; the browser converts it). So do fixed phrases in
  `guide_gesture_compile` (server-side, no model call): “close all
  windows” → `close_windows {all:true}`, “open/close music app” →
  `open_app`/`close_windows {app:music}`, and “mute toggle” →
  `mute_toggle`, a `helpDoAction` branch that reads `/manager/sound_status`
  and posts the flipped value to `/manager/sound/mute`. Saves are
  serialized in the page (one in flight at a time) and a save reply only
  rewrites its own row's DOM, so saving one gesture cannot revert another. Changing
  the picker to a built-in action is respected even with text in the box
  (the text then reads as a note). The server does **not** promote text on
  read or bind: an earlier version of that rule hijacked a Middle_Finger
  row whose note said "close all windows" beside `close_all`, compiling it
  into an unrelated screen action instead of closing the windows.

## One camera window and the continuous watch

The camera belongs to `face_tracking.js`; this script borrows the one shared
stream through the gate's bounded-session API, guarded with `typeof` so the
feature stays dormant when the API is absent:

- `window.jawnosFaceGate.session(ms)` — resolves with the shared `<video>` for
  a bounded window;
- `window.jawnosFaceGate.sessionEnd()` — called on every exit path (timeout,
  action done, model error, toggle off, hidden page), so no path leaves the
  camera open;
- `window.jawnosFaceGate.holdStart('gesture')` / `holdStop('gesture')` — while
  "Watch for camera gestures" is on, the privacy shutter is open, and the page
  is visible (or hidden with the desktop/adaptive Jawn on the glass), a named
  hold keeps the one shared stream open continuously, so the webcam light no
  longer cuts out between checks.

Never does this script call the browser's camera API itself.

Only one window is active at a time. A **rating window** is 7 s and opens when
a fresh verdict bar appears and the rating switch is on; it closes itself
after the prompt and returns to watching if the watch switch is on. A
**watch window** is persistent and opens while "Watch for camera gestures" is
on: one long-lived loop with the gesture hold keeping the camera open until
the switch goes off or the page hides without the native Jawn. Hand landmarks
are sampled about 8 Hz (`120 ms`), face landmarks about 4 Hz (`250 ms`). It
runs while the page is visible, or while hidden when the desktop/adaptive Jawn
is on the glass (`window.jawnosCompanionCameraAllowed()`): the shared camera
hold keeps the device open and the gesture loops ride the same `<video>`
stream (on Linux the same `/dev/video*` device eye tracking uses). On a hidden
page with no native Jawn, when the privacy shutter is closed, or when the
switch goes off, the window ends
(`sessionEnd()` / `holdStop('gesture')`) and timers are cancelled. A verdict bar arriving during a watch window reuses it
and remembers the bar; extra pending bars are capped at 4. Hand landmarks are
sampled about 8 Hz (`120 ms`), face landmarks about 4 Hz (`250 ms`).

## Privacy, battery and limits

- The camera opens only while a window or the gesture hold needs it; off means
  no camera. The watch switch uses battery by design (continuous watching),
  which is why it is off by default and separate from the rating switch.
- No picture is uploaded and none is kept: frames are read sample by sample
  from the borrowed video and dropped, the face canvas is memory-only, and
  nothing is written to any browser storage. The only thing stored is the
  binding (gesture → action/text/compiled JSON) on the server.
- The verdict stored is the same bit a mouse click would store.
- Face landmarks degrade in a dark room or with the head partly out of frame;
  hand landmarks need the hand in view and reasonably lit. Built-in labels
  still work when landmarks are noisy.
- Qt WebEngine (the desktop app) may refuse WASM or media capture; the seam
  degrades to "camera gesture unavailable" / "gesture model unavailable" and
  the manual controls always work.
- The gaze-to-window slice and eye tracking share the same camera owner but
  run their own loops; this script never touches the pointer. While Eye tracking
  and Facial recognition are on, `eye_tracking.js` holds a named camera hold
  (`jawnosFaceGate.holdStart('gaze')`) that keeps the one stream open and
  re-verifies the owner face every 4.5 s; a gesture window opens and ends its own
  bounded session over that hold, so the gaze keeps running when the gesture
  window closes and the gesture check keeps working while the gaze runs. With
  the desktop/adaptive Jawn active, the hidden page keeps its gesture watch on
  that hold too (`documentHidden()` asks `window.jawnosCompanionCameraAllowed()`),
  and a surface change while hidden re-syncs it through
  `window.jawnosGestureWatchSync`.

## Tests

- `t/guide-feedback-gesture.t` — the existing rating switch (setting, route
  op, template checkbox, layout global, help topic controls/description,
  bundle entry, JS wiring, vendored files and licence rows) plus the gesture
  panel, watch op, engine wiring, action dispatch and pure helpers under node.
- `t/guide-gesture-engine.t` — the gesture engine and panel specifics: DOM
  ids/labels/options/data attributes, help topic, `close_all`/`fuck_you`
  delegation, route payloads, continuous watch and gesture hold, privacy guards,
  and functional node tests of `jawnosHandGesture`, `jawnosWaveState`,
  `jawnosHeadGestureState`, `jawnosGestureConfirmState` and
  `jawnosFeedbackTogglePatch`.
- Existing suites that observe the neighbourhood: `t/11-help.t`,
  `t/63-js-parts.t`, `t/268-csp.t`, `t/99-untested.t`,
  `t/2022-inline-handlers.t`.


## WebGL requirement (desktop software path)

MediaPipe Tasks Vision uploads every frame through WebGL. The desktop shell's
software path includes ANGLE SwiftShader (`--use-gl=angle --use-angle=swiftshader
--enable-unsafe-swiftshader`) beside `--disable-gpu --disable-gpu-compositing`
so a software-path machine still has a WebGL context without a failing hardware
GPU process. If a window still has no WebGL, the engine checks
`canvas.getContext('webgl2') || canvas.getContext('webgl')` before it opens a
camera window and shows "Camera gestures need WebGL, which this window does not
offer." instead of letting `recognizeForVideo` throw. The recognizer falls back
from the GPU delegate to the CPU delegate when the GPU graph fails; the table's
Qt WebEngine needed the CPU delegate and then recognised from the shared camera.


The status line reads "Watching for a gesture…" while the continuous watch is
open, "Watching is paused." only when the page is hidden, "Privacy shutter is
closed." while the shutter is closed, and "Camera gestures are off." when the
watch switch is off.
