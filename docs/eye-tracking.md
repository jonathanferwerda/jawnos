# Eye tracking and the facial gate

The Accessibility pill in Display (`templates/apps/display.html.ep`) carries the
eye-tracking, facial-recognition and voice-recognition controls, each with its
long explanation behind a question mark. The camera gestures stay in the Guide
pill in Intelligence (`templates/apps/intelligence/guide.html.ep`):

- **Eye tracking** (`health/eye_tracking`, a machine setting): turns the
  tracker on. With **Facial recognition** (`health/face_tracking`, also a
  machine setting) on and a calibration saved, the camera reads the eyes and the
  OS pointer follows them. While both switches are on, eye tracking holds the
  shared camera stream continuously (see the gaze hold below); turning either
  switch off closes it, and hiding the page closes it too unless the desktop or
  adaptive Jawn is active. The tracked point is drawn as a ring
  (`#jawnos_gaze_ring`) and a small lock-state badge (`#jawnos_gaze_badge`), and
  is dispatched as a `jawnos:gaze` event and `window.jawnosGaze`.
- **Move the pointer with your eyes** (`health/eye_pointer`, a machine
  setting, **on** by default): when on, the unlocked gaze moves the mouse
  pointer; when off, eye tracking still draws the gaze ring and feeds the
  Guide's window hint, but the eyes do not move or click the pointer. The Guide
  and voice can toggle it with `intelligence/eye_pointer`. See "Gaze pointer
  detached, edge push, drag and right-click (slice 4)" below.
- **Click by dwelling** (`health/eye_click`, a machine setting, off by
  default): while the pointer is unlocked, holding the gaze on one spot for
  about a second fills the ring (`data-dwell`) and sends a left click with the
  same gaze post. The server also checks the switch and the same face lease; a
  click still places the pointer at the gaze point when Move the pointer with
  your eyes is off, and the phone taps the screen at that point through the
  accessibility service. See "Dwell click (slice 3)" below.
- **Right-click by dwelling** (`health/eye_right_click`, off by default): when
  Click by dwelling is on, a dwell sends a right click instead of a left click.
  On the phone it is a long press at the gaze point.
- **Drag by dwelling** (`health/eye_drag`, off by default): when Click by
  dwelling is on, the first dwell grabs (button down) and the next drops
  (button up) while the gaze moves the pointer. A held drag is released when
  the face locks, the pointer detaches, the switch goes off, the mouse takes
  over, the session stalls or the page is hidden. The phone replays the drag
  from grab to drop as one gesture.
- **Scroll at the screen edge** (`health/eye_edge`, off by default): when Move
  the pointer with your eyes is on, resting the gaze in the outer 0.03 screen
  band scrolls that way on the desktop; the outer band does not dwell-click
  while edge push is on. The phone ignores the wheel.
- **Gaze hold**: while Eye tracking and Facial recognition are on, `eyeApply()`
  claims `window.jawnosFaceGate.holdStart('gaze')` and releases it with
  `holdStop('gaze')` when either switch goes off, when the privacy shutter is
  closed, or when the page hides and no
  native desktop/adaptive Jawn is active. `thejawn_companion.js` exposes
  `window.jawnosCompanionCameraAllowed()`: it is true when the page is visible,
  or when hidden and the native Jawn is on the glass (`data-voice-native` for
  the desktop widget, `data-voice-overlay` for Android, or adaptive with its
  native companion up). The gaze loop, dwell/edge/drag checks, face verify timer
  and native ring all use the same rule, so minimizing the WebUI no longer stops
  the camera while the floating Jawn is out. A second named hold
  (`holdStart('gesture')`) keeps the shared stream open continuously while the
  camera gesture watch is on, and `holdStart('calibration')` covers a slow
  calibration run. The holds keep the ONE shared stream open without a session
  timer and re-verify the owner face every 4.5 s inside the server's 8 s
  unlock lease. Gesture windows (`guide_feedback.js`) and Guide turns still
  open and close their own bounded sessions over that stream: ending their
  session only drops their own count and never closes the stream or stops the
  gaze loop.
- **Privacy shutter**: `health/camera_shutter` (a machine setting, off by
  default) is a software shutter shown as **Privacy shutter** in Display →
  Accessibility and in the Guide camera-gestures panel. When on it rejects
  `session()` / `holdStart()` and closes any live stream in
  `face_tracking.js`, so eye tracking and camera gestures pause while their
  switches stay on; the gaze ring hides and both status lines say the shutter
  is closed. Toggling posts `{ op: 'camera_shutter', value }` to
  `/manager/intelligence/guide`, broadcasts `cameraShutter`, and opening it
  re-applies both holds. The laptop's ASUS webcam exposes only a read-only UVC
  `privacy` control, so this is a software gate, not a hardware shutter.
- **Facial recognition**: the gate, and it is required for pointer movement.
  `public/js/manager/face_tracking.js` loads the vendored face-api.js
  (`public/js/vendor/face-api/`, see `docs/THIRD-PARTY.md`) only when a face is
  needed, opens the camera through `getUserMedia`, measures one 128-number
  descriptor and posts only that vector. No picture is uploaded or kept. The
  server seals the vector in `face_profile` (`lib/JawnOS/Domain/FacePrint.pm`)
  and compares a new descriptor by euclidean distance (threshold 0.55 by
  default, `face/face_threshold` overrides it).
- **Capture and enrol** / **Forget**: one face profile per enrolment for the
  house's owner (principal). Only the owner may enrol, forget or verify.
- **Calibrate eyes** / **Forget calibration**: `public/js/manager/gaze_tracking.js`
  asks the shell for full screen (the Qt shell grants it), opens a long bounded
  camera session plus a calibration hold that covers the whole run, then shows a 13-step calibration
  spanning 4%-96% of the **full-screen frame** (the display when fullscreen;
  otherwise the larger extent of the reported screen and the window, with a
  hint that the edges are missed when the dots cannot reach them):
  - nine grid dots with the head held still, so the fit measures the
    eye-in-socket range; a sample whose head pose has drifted past the
    tolerance is skipped;
  - four centre-dot steps asking the person to keep looking at the dot while
    turning the head left, right, up and down, which teaches the head-pose
    terms so turning the head no longer fights the eye point.
  The script fits each screen axis separately on a compact basis (eye offset,
  head yaw/pitch, the eye-by-head interaction and a nonlinear eye term), with
  standardized least squares, a scale-free ridge and an outlying point dropped
  when it is far from the fit. Screen fractions use `window.screen.width/height`
  and the window's `screenX/screenY` on desktop, or the Android app's
  `window.JawnDisplay.metrics()` full display and WebView rect in physical
  pixels on the phone, not the window size. Only the fitted coefficients and
  their standardization are kept, in this browser's `localStorage` under
  `jawnos_eye_gaze_cal_v2`; no video or sample is stored, and a v1 calibration
  is ignored (recalibrate once). Esc cancels. When calibration ends, is
  cancelled or fails it releases its session, so the stream closes unless
  another session still needs it.
- **Start/stop from the Guide**: the Guide has the jawncode action
  `intelligence/eye_tracking` (`perl/gb/app_actions.jawncode`), which posts
  `value=on|off` to `POST /manager/intelligence/eye_tracking`. That route turns
  both the Eye tracking and Facial recognition switches together and sends the
  `eyeTracking` console command to every live page, so the camera and gaze loop
  start or stop without a reload. Clear phrases ("start eye tracking", "turn eye
  tracking off", "stop the eye tracker") are also an intent plan in `perl/help.pl`.
- **Detach from the mouse from the Guide**: a second jawncode action
  `intelligence/eye_pointer` posts `value=on|off` to
  `POST /manager/intelligence/eye_pointer`, writes the machine's
  `health/eye_pointer` row and sends the `eyePointer` console command. Clear
  phrases ("detach the gaze from the mouse", "move the pointer with your eyes",
  "gaze pointer on/off") are an intent plan too.
- **Edge, drag and right-click from the Guide**: jawncode actions
  `intelligence/eye_edge`, `intelligence/eye_drag` and
  `intelligence/eye_right_click` post to their matching
  `/manager/intelligence/eye_*` routes, write the machine setting and send
  `eyeEdge`, `eyeDrag` or `eyeRightClick`. Clear phrases in `perl/help.pl`
  (`eye_gesture_intent_plan`) cover them: "turn edge push off", "drag by dwelling
  on", "right-click with your eyes off".

Routes (`lib/JawnOS/Routes/manager_intelligence.pm`):

| Route | What it does |
| --- | --- |
| `POST /manager/intelligence/guide` | `op=eye_tracking` / `op=face_tracking` / `op=eye_click` / `op=eye_pointer` / `op=eye_edge` / `op=eye_drag` / `op=eye_right_click`, `value=on|off`; writes the machine's `health` setting row |
| `POST /manager/intelligence/face` | `op=enroll` / `op=forget` (owner only), `op=verify` (owner only; compares against the owner's profiles only and, on a match, arms the short-lived unlock) |
| `POST /manager/intelligence/gaze` | one screen-fraction gaze point `nx`, `ny`; owner only, requires both switches and a live unlock, then moves the pointer through `remote_input_apply` (`perl/remote_input.pl`) on desktop or `device_call('pointer.move')` on the phone. A plain move or `wheel=up|down|left|right` needs `health/eye_pointer` on and wheel also `health/eye_edge`; `click=1` needs `health/eye_click` on and adds a left (or `button=right` with `health/eye_right_click`) click on desktop or `device_call('pointer.click')` on the phone; `drag=start|end` needs `health/eye_drag` on, with the desktop `drag=end` always releasing the button |
| `POST /manager/intelligence/eye_tracking` | `value=on|off`; turns Eye tracking and its Facial recognition gate together and tells live pages through the `eyeTracking` console command (the Guide's jawncode action `intelligence/eye_tracking`) |
| `POST /manager/intelligence/eye_pointer` | `value=on|off`; writes `health/eye_pointer` and tells live pages through the `eyePointer` console command (the Guide's jawncode action `intelligence/eye_pointer`) |
| `POST /manager/intelligence/eye_edge` | `value=on|off`; writes `health/eye_edge` and sends `eyeEdge` (action `intelligence/eye_edge`) |
| `POST /manager/intelligence/eye_drag` | `value=on|off`; writes `health/eye_drag` and sends `eyeDrag` (action `intelligence/eye_drag`) |
| `POST /manager/intelligence/eye_right_click` | `value=on|off`; writes `health/eye_right_click` and sends `eyeRightClick` (action `intelligence/eye_right_click`) |

The Manager runs as a prefork pool, so the face unlock is not a worker's memory
flag: `face_print_unlock_grant` / `face_print_unlock_check` /
`face_print_unlock_clear` keep a locked lease built from a verified owner face
for 8 seconds per device in `~/.president/gaze_unlock.json`. A mismatch clears
it, and enrolling or forgetting a profile clears it too. The page reads the two
switches in `lib/JawnOS/Domain/Desk.pm` and
`templates/layouts/manager.html.ep` (`jawnos_eye_tracking`,
`jawnos_face_tracking`); `public/js/manager/intelligence.js` calls
`jawnosEyeTrackingGuideReady()` when the Guide pill loads.

## How the gaze point is measured

`public/js/manager/gaze_tracking.js` uses the same one camera stream and the
same face-api.js nets that the face gate already owns (`jawnosFaceGate.ensureCamera`).
The camera is asked for 1920x1080 at 30 fps (`width/height/frameRate` ideals) so
a 720p or 1080p webcam delivers its clearest mode and others settle for what
they have. The frame is drawn to a canvas at the capture size, capped at a
1920 px longest side; `detectSingleFace(...).withFaceLandmarks()` runs with
`inputSize: 416` on frames 960 px or wider (320 otherwise) and gives the 68
landmarks. Each eye's pixels are read only inside its eye box
(`ctx.getImageData(x0, y0, bw, bh)`), so a 1080p frame does not copy the whole
picture into memory. For each eye, the
dark iris/pupil centroid is measured inside the eye's **inset contour polygon**
(not its axis-aligned box), in the eye's own corner-to-corner rotated frame,
with a percentile threshold and a contrast check; both axes are normalized by
the corner distance rather than the blinking lid height. A frame is dropped
when the eye contrast is too low or the two eyes disagree. Head pose comes
from the landmarks: the nose tip's offset from the midpoint of the two eyes in
the face's eye-line frame, normalized by the inter-ocular distance, giving yaw
and pitch (translation moves both together and cancels). The fitted model maps
the averaged eye offset plus the head pose and their interaction to screen
fractions.

The screen point is median-of-three filtered to reject a single glitch, then run
through a One Euro filter: a still point is smoothed heavily, a fast saccade
passes with low lag. A frame gap (the face left the camera) restarts the filter.
The eye status line appends `Camera: 1280×720 @ 30 fps` while the camera drives
the gaze, read from the live video track's settings
(`window.jawnosFaceGate.cameraText()`); the gesture status line shows the same
reading while a gesture window has the shared camera open. A closed camera or
the mouse-test source appends nothing.
Moving the physical mouse pauses the injected pointer for 1.5 seconds so the
person can always take over; a pointer event at the window edge while the gaze
target is outside the viewport is our own injected move leaving the page, so it
does not count as a mouse takeover.

## Bounded camera sessions (slice 2)

The camera runs in sessions instead of whenever the switches are on, so the two
toggles no longer drain the battery:

- `window.jawnosFaceGate.session(ms)` returns a Promise for the one shared
  `<video>` element (rejecting with an `Error` when there is no camera). It
  opens the existing stream for at most `ms` (clamped to 500-30000 ms, default
  12000), performs **one** face descriptor verify at session start when the gate
  is wanted (`jawnos_face_tracking` on), and skips the verify entirely when it
  is off — a caller such as the feedback agent gets a plain camera session with
  its own toggle. Calling `session(ms)` again while a session runs extends the
  timer and reuses the open stream (never a second `getUserMedia`).
- `sessionEnd()` ends the caller's session and closes the stream if nothing
  else (an enrol, a calibration hold, a gaze hold, another session) needs it;
  `sessionActive()` reports whether one is live or a hold is active. The expiry
  timer closes the stream by itself when the last session runs out and no hold
  remains.
- `holdStart(name)` / `holdStop(name)` / `holdActive()` are the named holds that
  do not expire with a session. Eye tracking owns `'gaze'` while both switches
  are on and the page is visible or the native desktop/adaptive Jawn is active;
  camera gestures own `'gesture'` while "Watch for camera gestures" is on;
  calibration owns `'calibration'` while the dots run. A closed privacy shutter
  rejects `session()` and `holdStart()` and closes the stream at once, whatever
  holds are claimed; opening it lets eye tracking and gesture watch re-apply
  their holds. A periodic recursive
  timeout re-verifies the owner face every 4.5 s so the pointer stays unlocked
  between checks.
- Facial recognition alone still opens nothing: toggling it calls `start()` /
  `stop()`, which mark the gate wanted/idle and only arm the verify timer when a
  hold or a session actually needs the camera.
- Sessions open from the Guide turn paths through `window.jawnosFaceTurnSession(ms)`
  (~12 s, refreshed on submit): dictation/listening start
  (`public/js/manager/help/02_converse_coding_wiring.js`, `helpListenToggle`)
  and each submitted turn (`helpAgentStep`, the associate in
  `public/js/chunks/assistant.js`, `thejawnBubbleStep` in
  `public/js/manager/thejawn_companion.js`, and the empty-Send listen in
  `public/js/manager/help/01_music_speech.js`).
- The gaze loop (`gaze_tracking.js`) runs while the gaze hold is active (or a
  calibration is running): the hold makes `sessionActive()` true while Eye
  tracking and Facial recognition are on, so the camera gaze and pointer keep
  running continuously and are not stopped when a gesture window or Guide turn
  closes its own session. The gesture watch holds the same stream continuously
  while its switch is on, and the gaze loop re-reads the gate's live `<video>`
  each tick so a stream that closed and reopened under it resumes without a
  reload. Slice 1's in-memory `gaze.log` keeps filling only
  while camera gaze is active, still bounded to 24 samples and never stored.

## Gaze prefers the full screen

Gaze fractions always span the **full display**, never the smaller WebUI window:

- On the phone `window.JawnDisplay.metrics()` remains the full display.
- On desktop without native metrics, `eyeScreen()` takes the larger extent of
  `window.screen.width/height` and the window chrome (`outerWidth/outerHeight`),
  and `gaze_tracking.js` places calibration dots over that same frame (in
  fullscreen calibration, the whole display).
- Each injected gaze point carries `frame_w`/`frame_h` (the page's full-screen
  extents in device px) and each gaze body may carry
  `display: {width, height}`; the server hit-tests against those extents when
  present (`gaze_target_turn_context`), so on a scaled display the resolver uses
  the same frame the fractions were measured over and cannot name a neighbouring
  window. `scripts/desktop_x11.pl --windows` now reports the X11 display size
  alongside the windows, and `guide_device_window_list` prefers it over
  `remote_input::screen_geometry()` for exactly this alignment.

## Dwell click (slice 3)

Gaze can click an opt-in spot by dwelling on it:

- A new machine setting `health/eye_click` (Guide panel switch **Click by
  dwelling**, `#health_eye_click`; layout global `jawnos_eye_click`) is off by
  default. `Desk.pm` and `perl/gb/01_state_and_defaults.pl` carry it as a
  machine pair, and the guide route accepts `op=eye_click`.
- In `public/js/manager/eye_tracking.js`, while the camera gaze is unlocked and
  the switch is on, a sample held within a 0.035 screen-fraction radius of its
  anchor for 1200 ms (about ten frames at the 10 Hz tracker) posts the gaze
  point with `click=1`. The ring fills and carries `data-dwell` (0-100) while it
  waits. Moving the eyes outside the radius starts a new dwell; after a click
  the same spot does not click again until the gaze leaves and returns, and a
  physical mouse move or a face lock resets it. The click waits if a pointer
  move is in flight so the two land in one batch.
- `POST /manager/intelligence/gaze` accepts optional `click=1` only when
  `health/eye_click` is on, after the same owner, switch and face-unlock checks
  as a move. On desktop it injects a move followed by left button down and up
  (`remote_input_apply`). On the phone it calls `device_call('pointer.click')`,
  where the app taps the screen at the gaze point with `dispatchGesture`.
- No sample, click or dwell is stored, and the click is still gated by the
  owner's face at the server as well as in the page.

## Gaze pointer detached, edge push, drag and right-click (slice 4)

- **Move the pointer with your eyes** (`health/eye_pointer`, machine setting,
  on unless explicitly `off`; `#health_eye_pointer`, `jawnos_eye_pointer`) lets
  the gaze be detached from the mouse without turning tracking off. The page
  (`public/js/manager/eye_tracking.js`, `eyePointerOn()`) skips the continuous
  gaze posts, dwell clicks still post `click=1`, and the ring and badge say the
  pointer is detached. The server enforces the same split in `action_92409`: a
  move or wheel is refused while detached, a click is allowed when
  `health/eye_click` is on.
- **Guide/voice**: the jawncode action `intelligence/eye_pointer` in
  `perl/gb/app_actions.jawncode` and its fallback row in
  `perl/gb/11_voice_actions_system.pl` post `value=on|off` to
  `POST /manager/intelligence/eye_pointer` (`action_92412`), which writes the
  machine setting and broadcasts the `eyePointer` console command
  (`public/js/chunks/console_router.js`, `window.jawnosEyePointerSet`). Clear
  shapes in `perl/help.pl` (`eye_pointer_intent_plan`) cover attaching and
  detaching the gaze, gaze pointer on/off and moving the pointer with your eyes;
  phrases about the master switch stay with eye tracking.
- **Edge push**: `health/eye_edge` (Guide switch **Scroll at the screen edge**,
  off by default) must be on with the gaze attached and unlocked. A sample
  resting in the outer 0.03 screen-fraction band for 600 ms
  posts `wheel=up|down|left|right` every 300 ms (`eyeEdgeUpdate` / `eyeEdgeDir`);
  the server injects a move plus the matching wheel event on desktop. The outer
  band does not dwell-click while edge push is on. The phone ignores the wheel
  and moves the cursor as before.
- **Right-click and drag**: `health/eye_right_click` makes the dwell button
  `right` instead of `left` (`button=right` on the gaze post; phone
  `pointer.click` sends a 650 ms long-press). `health/eye_drag` makes a dwell
  send `drag=start` (desktop: move + left button down) and the next dwell send
  `drag=end` (desktop: button up; phone: `pointer.drag` from `from_x/from_y` to
  `nx/ny` as one gesture). The client releases a held drag on face lock, a
  detach, switch off, mouse takeover, session stall (`DRAG_STALE_MS`), hidden
  page and `pagehide` (with `sendBeacon`), and the server handles a desktop
  `drag=end` right after the owner check so the button cannot stick.
- **Phone click**: `POST /manager/intelligence/gaze` with `click=1` now calls
  the app's `pointer.click` bridge on the phone, and the Android
  `JawnAccessibilityService` taps the gaze point with `dispatchGesture` (the
  service declares `canPerformGestures`).

## Looking at a window (slice 1)

When the person asks the Guide something with Eye tracking on, a small
in-memory log of the last camera gaze samples rides the turn so the Guide can
be told which window the eyes were mostly on:

- `public/js/manager/eye_tracking.js` keeps at most 24 camera samples in memory
  (`gaze.log`, about 2.4 seconds at the 10 Hz tracker, which now runs only
  during a camera session). `window.jawnosGazeTurn()`
  returns up to 12 of them from the last 2.5 seconds as
  `{ samples: [ { nx, ny }, ... ] }`, or nothing when fewer than 3 are fresh or
  eye tracking is off. It is never written to storage and disappears when the
  tracker stops.
- The Help window, the window associates and the companion bubble send that
  body as the `gaze` parameter on `POST /manager/help/act`.
- `lib/JawnOS/Domain/GazeTarget.pm` parses it (`gaze_target_meta_from_json`,
  bounded to 16 samples and clamped to the screen), checks the machine's
  `health/eye_tracking` switch, asks `guide_device_window_list`
  (`lib/JawnOS/Domain/GuideDevice.pm`, `scripts/desktop_x11.pl --windows` plus
  the screen size) for the local windows and their rectangles, and resolves
  by majority (`gaze_target_resolve`): the last window in stacking order that
  contains each sample gets its vote, the leader must own at least 60% and at
  least 2 samples with no tie. Minimized, private and zero-size windows never
  vote. Anything else (no samples, too few, no screen or window list, all
  outside, a tie) stays silent.
- `gaze_target_prompt` adds one prompt line beside the voice speaker line:
  `When they spoke their eyes were mostly on the "<title>" window (<app>)...`
  and calls it a hint from the eyes, not proof.
- The phone's bridge names one window at a time, so it declines the window
  list for now and the hint stays silent there. Wayland desktops without an
  X11 reader decline the same way.
- No pointer move, click or stored sample is added by this slice; the gaze
  pointer above is unchanged and still gated by the face unlock.

## Native desktop gaze overlay

The Manager page draws the gaze ring as `#jawnos_gaze_ring`, which is only
inside the WebUI window; on the Linux desktop the ring is drawn natively
instead so it stays visible over other applications:

- The Qt shell (`desktop/jawnos_desktop/qt_shell.py`) and the WebKitGTK shell
  (`desktop/jawnos_desktop/gtk_shell.py`) advertise
  `window.JawnDesktop.gazeOverlay` (from `bridge.GAZE_OVERLAY_JS`) and accept a
  `gaze_overlay` action on the existing `jawnos` page bridge. The page posts
  `{ action: 'gaze_overlay', op: 'show', nx, ny, locked, dwell, edge, drag }`
  (throttled to a position change of about 0.0015 screen fraction or a state
  change) and `op: 'hide'` when tracking stops, the page hides or on
  `pagehide`.
- The shell draws a small (48 px) frameless, transparent, non-focused,
  click-through window at `nx * display_width, ny * display_height`: solid
  yellow when unlocked, grey dashed when locked, with a fill that follows the
  dwell and a centre dot while a drag is held. On Qt it uses
  `WindowTransparentForInput`, `WindowStaysOnTopHint`, `WindowDoesNotAcceptFocus`
  and `WA_TranslucentBackground`; on GTK `set_keep_above(True)`,
  `set_accept_focus(False)` and an empty input shape. A compositor that does not
  honour stay-on-top (some Wayland compositors) may still put windows over it.
- While the native overlay is available the page hides the DOM ring so there is
  one ring; a plain browser (no `JawnDesktop.gazeOverlay`) keeps the DOM ring.
  The Android app already draws its own `TYPE_ACCESSIBILITY_OVERLAY` dot.
- The ring is hidden on a Manager page load, a closed Manager window, renderer
  loss and shell exit, so a stale ring cannot stay on the glass.

## What this does and does not do

- Moving the pointer needs **both** switches on, **Move the pointer with your
  eyes** on (it is on by default) and a face matching the owner's enrolled
  profile at the server as well as in the page. Another person, a mismatched
  face, or a missing face keeps the pointer locked. The face profile is still a
  measurement, not a password: a photograph is not prevented, and it never
  unlocks the house or any other action.
- Facial recognition alone never holds the camera open: the gaze hold starts
  only while **Eye tracking** is also on and the page is visible, and stops when
  the page is hidden or either switch goes off. Enrolling a face still opens the
  camera for that press. Without the gate check the phone kept the camera and
  the face nets running every three seconds with eye tracking off.
- Pointer moves are injected on the desktop through `perl/remote_input.pl`
  (`remote_input::inject_batch`, `move`) on X11 (`xdotool`) and Wayland
  (`dotool`/`ydotool`). On the phone (Android) the route calls the jawnos-app
  device bridge `pointer.move` / `pointer.click`; the app's
  `JawnAccessibilityService` draws a small yellow gaze dot in a
  `TYPE_ACCESSIBILITY_OVERLAY` window, hides it when the gaze stops, and taps
  the gaze point with `dispatchGesture` when the route asks for `pointer.click`.
  It needs the JawnOS accessibility service turned on; no draw-over permission
  is needed.
- On the Linux desktop the ring is the native overlay described above (Qt and
  GTK shells); in a plain browser it stays the DOM ring inside the page. The
  camera runs while the page is visible, and also while the WebUI is minimized
  or hidden when the desktop or adaptive Jawn is active: the camera hold, gaze
  loop, face re-verification, pointer, native ring and the camera gesture watch
  then keep running. On a
  WebUI-only surface (or a plain browser with no native Jawn) hiding still
  closes the camera. On the phone the app's WebView still pauses when Android
  backgrounds it (see "On the phone" below). On battery Chromium may throttle
  a hidden view unless the desktop keeps it live (`JAWNOS_DESKTOP_POWER=0`); on
  mains it already does.
- Calibration and tracking are live-only apart from the stored coefficients.
  No tracker sample is stored.
- Gaze clicks only by dwelling, and only when **Click by dwelling** is on: a
  held gaze sends one click through the same owner-face gate and the server's
  switches; **Right-click by dwelling** makes it a right click and **Drag by
  dwelling** makes the first dwell grab and the next drop. Edge push (with
  **Scroll at the screen edge** on) scrolls on the desktop when the gaze rests
  in the outer band. The phone taps, long-presses and drags through the app.
  Double-click and pinch are not implemented.
- The desktop app (Qt WebEngine or the WebKitGTK fallback) and the Android app's
  `JawnWebViewActivity` load the same bundles; Android's WebView already grants
  `getUserMedia` video capture via its `onPermissionRequest` and `CAMERA`
  permission, and the desktop shell grants `MediaVideoCapture` to house origins.

## On the phone (jawnos-app)

- `JawnWebViewActivity` registers `window.JawnDisplay.metrics()` (the full
  display in physical pixels plus the WebView's own location and size) so
  calibration maps its dots to real screen fractions between the system bars.
  `DeviceService` also answers `display.metrics` and exposes `pointer.move` /
  `pointer.hide` / `pointer.click` / `pointer.drag`; `JawnAccessibilityService`
  is the overlay cursor, the gesture tapper (a right click is a 650 ms
  long-press) and the drag path dispatcher.
- The Guide and voice actions are the same: `intelligence/eye_tracking` turns
  the two switches on/off for the phone and sends the live `eyeTracking`
  console command; `intelligence/eye_pointer`, `intelligence/eye_edge`,
  `intelligence/eye_drag` and `intelligence/eye_right_click` attach or detach
  the gaze and toggle the gesture switches with `eyePointer`, `eyeEdge`,
  `eyeDrag` and `eyeRightClick`; the phone route then drives the native cursor,
  taps, long-presses or drags it. The gaze route's accessibility errors say
  "Turn on the JawnOS accessibility service to move the phone pointer", to click
  or to drag when the service is off.
- The tracker runs in the JawnOS WebView page, so the JawnOS app must be the
  foreground page (or the WebView must stay running) for the camera and gaze
  feed; leaving the app pauses the page. The overlay pointer is drawn by the
  accessibility service over whatever is on screen.
- `JawnPointerMath` is the pure fraction-to-pixel clamp in the app repo,
  pinned by `JawnPointerMathTest` in its `scripts/t/sensors.t`.

## Testing

- `perl scripts/run_tests.pl --jobs 2 t/eye-tracking.t` exercises the sealed
  profile, distance matching, the short-lived unlock lease, owner-only
  enrol/forget/verify, the gaze route gating and clamping, the dwell-click
  setting and click injection, the gaze-pointer switch, the edge switch, edge
  push, the phone tap, drag by dwelling, right-click by dwelling, the v2 gaze
  model (eyes plus head pose, robust eye measurement, adaptive filter and the
  13-step calibration), the gaze_overlay bridge action and the template/script
  wiring. `t/185-desktop-qt-shell.t` and `t/187-desktop-engines.t` pin the Qt and
  GTK native overlay widgets and the marker; `t/187-desktop-engines.t` also pins
  the desktop engine registry (qt, webkit, the opt-in jawn-web entry and its
  declared capability floor) and both panels' engine choices. The desktop
  shells' Wayland tray is pinned there too: a self-hosted layer-shell dot and
  layer-shell menu on Wayland, with the X11 tray path still kept.
- Vendor smoke check (no camera): load
  `/js/vendor/face-api/face-api.min.js`, load the three nets from
  `/js/vendor/face-api/weights`, run one `detectSingleFace` on a blank canvas.
  Verified in headless Chromium: `OK backend=webgl result=none`.
- Live: open the desktop app, Display → Accessibility, press Capture and enrol
  (allow the camera), tick Eye tracking and Facial recognition, press Calibrate
  eyes, hold your head still and look at each of the nine dots, then keep looking
  at the centre dot while turning your head left, right, up and down. Then look
  around the screen, including at another application's window: the ring stays
  visible above it and the pointer follows while your face is unlocked and keeps
  running past the old session length.
  Cover the camera or show another face and the ring locks and the pointer stops
  within a few seconds; a gesture watch window or a Guide turn ends without
  stopping the gaze.

## Large-file splits (2026-12-26)

`public/js/manager/thejawn_companion.js` is now an index plus numbered parts under `thejawn_companion/`; source-grep tests read the whole script via `js_source()`.
