# Camera-gesture feedback on Guide answers

A person who is looking at the Guide's answer can rate it without reaching for
the mouse: show the camera a thumbs-up or a thumbs-down while the short rating
window is open, and the page presses that thumb for them.

## The toggle

- Setting: `health / guide_camera_feedback`, values `on`/`off`, **house-wide**
  (`device => 'all'`, like `guide_weather_clothes`) and **off by default**.
- Panel: Intelligence → Guide → "Rate answers with a camera gesture"
  (`#health_guide_camera_feedback`) in `templates/apps/intelligence/guide.html.ep`.
- Route: `POST /manager/intelligence/guide` with `op=guide_camera_feedback`
  (`lib/JawnOS/Controller/manager_intelligence.pm`).
- Bootstrap: `desk_bootstrap_stable()` in `lib/JawnOS/Domain/Desk.pm` reads the
  house row (with a legacy per-device fallback) and the layout stamps
  `window.jawnos_guide_camera_feedback = 0|1`
  (`templates/layouts/manager.html.ep`).
- The change handler lives in `public/js/manager/guide_feedback.js` and mirrors
  the eye-tracking toggle in `eye_tracking.js`: post `op/value`, keep the global
  in step with the reply, roll the checkbox back on a failed post.

## The trigger

`guide_feedback.js` never edits the chat code. A document-level
`MutationObserver` watches for a verdict bar appearing — either a
`.help_chat_vote` pair inside `.help_chat_log` (the Help window, built by
`helpGuideAnswer`) or an `.assistant_thumbs` block (an Associate panel, built by
`assistantGuideAnswer`). Each bar is offered exactly one window (a WeakSet plus
the turn uuid). When a bar appears **and the toggle is on**, the script shows a
small status note beside it ("Show 👍 or 👎 to the camera") and opens a session.

## The session window

The camera belongs to `face_tracking.js`. This script only borrows it through
the gate's bounded-session API, guarded with `typeof` checks so the whole
feature stays dormant when the API is absent:

- `window.jawnosFaceGate.session(ms)` — resolves with the shared `<video>` and
  keeps the camera open for at most `ms` (we ask for 7000 ms), closing itself
  after;
- `window.jawnosFaceGate.sessionEnd()` — called on detection, timeout, model
  failure or toggle-off, so no path leaves the camera open.

Frames are read from the borrowed video about five times a second
(`SAMPLE_MS = 200`). Never does this script call `getUserMedia` itself.

## Recognition

Gesture recognition is **local**: MediaPipe Tasks Vision (Gesture Recognizer,
`@mediapipe/tasks-vision@0.10.14`) is vendored under
`public/js/vendor/mediapipe/` — the ESM bundle, both wasm loaders (SIMD and
nosimd), the wasm binaries and the `gesture_recognizer.task` float16 v1 model
(~8.4 MB). There is no runtime CDN dependency; the bundle is loaded with a
dynamic `import()` only while a window is open, and the recognizer runs in
`runningMode: 'VIDEO'` with one hand.

The built-in labels `Thumb_Up` and `Thumb_Down` feed a small pure state machine,
`jawnosGestureConfirmState(prev, name, score, need, min)`: the same label must
appear three samples in a row at a score of 0.7 or better before anything
happens. A confirmed thumb **dispatches a click on the bar's own
`span[verdict="good"|"bad"]`**, so `help.js`'s delegated handler still POSTs to
`/manager/help/feedback` with its full payload (turn, action, plan offer) and
the existing gesture/plan behaviour is unchanged. If the model files are missing
or fail to load, the window closes with a note and nothing is detected — the
detection is never faked.

## Privacy and battery

- The camera opens only for the few seconds after an answer, and only when the
  switch is on; off means no observer work and no camera at all.
- No picture is uploaded and none is kept: frames are consumed sample by sample
  in the page, nothing is written to localStorage or IndexedDB, and no canvas of
  a frame survives the sample.
- The verdict that is stored is the same single bit a mouse click would store.

## Limits

- One window at a time across the page; a second bar that appears during an open
  window is not offered one (its thumbs stay clickable as usual).
- Only the two static thumbs are recognised; 🤟✌️ etc. are ignored deliberately.
- Qt WebEngine (the desktop app) may refuse WASM or the media capture inside the
  session window; the seam degrades to "camera gesture unavailable" and the
  manual thumbs always work.
- The gaze-to-window slice and eye tracking share the same camera owner but run
  their own loops; this script never touches the pointer.

## Tests

- `t/guide-feedback-gesture.t` — the setting bootstrap, route op, template
  checkbox, layout global, help-topic controls and description, bundle entry,
  JS wiring assertions (observer, toggle guard, session calls, no
  `getUserMedia`, no storage, click on the verdict span), the pure confirmation
  state machine under a node sandbox, and the vendored files and licence rows.
- Existing suites that observe the neighbourhood: `t/11-help.t`,
  `t/63-js-parts.t`, `t/268-csp.t`, `t/99-untested.t`, `t/2022-inline-handlers.t`.
