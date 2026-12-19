# Eye tracking (mouse proof of concept) and the facial gate

The Guide pill in Intelligence (`templates/apps/intelligence/guide.html.ep`)
carries two switches and one profile section:

- **Eye tracking** (`health/eye_tracking`, a machine setting): the proof of
  concept. Until the camera reads eyes, the mouse stands in for them: while the
  switch is on, `public/js/manager/eye_tracking.js` turns every `pointermove` /
  `pointerdown` into a tracked gaze point, draws a ring at it (`#jawnos_gaze_ring`)
  and a small lock-state badge (`#jawnos_gaze_badge`), and dispatches a
  `jawnos:gaze` event (the seam a camera gaze source feeds later). The tracked
  point is also exposed as `window.jawnosGaze`.
- **Facial recognition** (`health/face_tracking`, a machine setting): the gate.
  With it on, the tracked point is unlocked only while the owner's face matches
  the enrolled profile. The ring is solid yellow when unlocked and grey, dashed
  and labelled locked otherwise.
- **Capture and enrol** / **Forget**: one face profile per enrolment for the
  house's owner (principal). `public/js/manager/face_tracking.js` loads the
  vendored face-api.js (`public/js/vendor/face-api/`, see `docs/THIRD-PARTY.md`)
  only when a face is needed, opens the camera through `getUserMedia`, measures
  one 128-number descriptor and posts only that vector. No picture is uploaded
  or kept. The server seals the vector in `face_profile`
  (`lib/JawnOS/Domain/FacePrint.pm`) and compares a new descriptor by euclidean
  distance (threshold 0.55 by default, `face/face_threshold` overrides it).

Routes (`lib/JawnOS/Routes/manager_intelligence.pm`):

| Route | What it does |
| --- | --- |
| `POST /manager/intelligence/guide` | `op=eye_tracking` / `op=face_tracking`, `value=on|off`; writes the machine's `health` setting row |
| `POST /manager/intelligence/face` | `op=enroll` / `op=forget` (owner only), `op=verify` (compares against the owner's profiles only) |

The page reads the two switches in `lib/JawnOS/Domain/Desk.pm` and
`templates/layouts/manager.html.ep` (`jawnos_eye_tracking`,
`jawnos_face_tracking`), and `public/js/manager/intelligence.js` calls
`jawnosEyeTrackingGuideReady()` when the Guide pill loads.

## What the proof of concept does and does not do

- Both apps render the same Manager page: the desktop app (Qt WebEngine or the
  WebKitGTK fallback) and the Android app's `JawnWebViewActivity` load the same
  bundles, so this one page script covers both. Android's WebView already
  grants `getUserMedia` video capture via its `onPermissionRequest` and
  `CAMERA` permission; the desktop shell already grants `MediaVideoCapture` to
  house origins.
- The mouse is the input source in this step, so the OS pointer is not moved
  by the tracker. Moving the OS pointer from a camera gaze source is the next
  slice: `perl/remote_input.pl` (`remote_input::inject_batch`, `move`) can
  inject a pointer move on X11 (`xdotool`) and Wayland (`dotool`/`ydotool`) once
  the source is eyes, gated server-side by the same face match.
- The face profile is a measurement, not a password. It gates this
  proof-of-concept control on the machine and never unlocks the house or any
  other action. A photograph of the owner is not prevented by this POC; do not
  treat it as a security boundary.
- No tracker samples are stored; the POC is live-only (ring, badge, status line
  and the `jawnos:gaze` event).

## Testing

- `perl scripts/run_tests.pl --jobs 2 t/eye-tracking.t` exercises the sealed
  profile, distance matching, owner-only enrol/forget, the verify path and the
  template/script wiring.
- Vendor smoke check (no camera): load
  `/js/vendor/face-api/face-api.min.js`, load the three nets from
  `/js/vendor/face-api/weights`, run one `detectSingleFace` on a blank canvas.
  Verified in headless Chromium: `OK backend=webgl result=none`.
- Live: open the desktop app or the Android app, Intelligence → Guide, press
  Capture and enrol (allow the camera), tick Eye tracking and Facial
  recognition, and move the pointer. Cover the camera or show another face and
  the ring locks within a few seconds.
