# Vision engine — eye gaze and gestures in the native camera path

> **Status:** optional `vision` runtime. The shared camera hub and the
> motion gate are in `jawn-video` (`src/camera.rs`, `src/vision.rs`); the
> hand gesture pipeline (`src/vision_hands*.rs`) and the face landmarker /
> gaze pipeline (`src/vision_face*.rs`) are behind `--features vision`. The
> default build links nothing new and every machine keeps the browser path.

## Why TensorFlow Lite / LiteRT

The gaze and gesture models are MediaPipe models, published as TensorFlow Lite
graphs (`.tflite`, sometimes inside a `.task` bundle). They run on LiteRT,
Google's current name for the TensorFlow Lite runtime, which is the runtime
those models are built for:

- no training or Colab run is needed — Google publishes the models;
- no model conversion step stands between the model and the runtime;
- the CPU accelerator uses the XNNPACK delegate for the small CNN graphs these
  tasks use.

ONNX Runtime is already in the tree for audio (sherpa/piper), but the
MediaPipe models would need conversion and a parity pass. The framework
difference is secondary to the real CPU levers: a low capture rate, a
downscaled luma gate, one shared capture, one face pass, int8/fp16 models and
hands only on motion.

## Build

The feature is opt-in, in the same shape as `sherpa` in the audio engine:

```sh
# the runtime library from the ai-edge-litert 1.4.0 wheel
python3 -m pip download --no-deps ai-edge-litert==1.4.0 -d /tmp/litert-wheel
unzip -j /tmp/litert-wheel/ai_edge_litert-1.4.0-*.whl \
  ai_edge_litert/libLiteRtRuntimeCApi.so -d /tmp/litert
export LITERT_LIB_DIR=/tmp/litert
perl scripts/build_video.pl --features vision
```

`LITERT_LIB_DIR` must contain `libLiteRtRuntimeCApi.so` from the
`ai-edge-litert` 1.4.0 wheel: the C API this binding was written against, with
XNNPACK built into the runtime. Verify the surface with:

```sh
nm -D "$LITERT_LIB_DIR/libLiteRtRuntimeCApi.so" | grep LiteRtCreateCompiledModel
```

Each model is compiled on the CPU accelerator with one thread
(`LiteRtSetCpuOptionsNumThread`), which keeps the always-on pass cheap.
`build_video.pl` stages the runtime shared library beside
`perl/video/jawn-video`, and `build.rs` adds `$ORIGIN` to its rpath. A staged
`libLiteRtRuntimeCApi.so` beside the engine keeps `vision` on for plain and
`--if-stale` rebuilds, so the supervisor does not drop it after a pull. A
missing `LITERT_LIB_DIR` or library fails loudly when `vision` was requested;
the default build (`serve,remote`, plus `gst` when available) is unchanged and
still falls back to the browser path.

## Model directory

A vision start names the camera source and an optional model directory:

```json
{"cmd":"video","action":"vision_start",
 "source":{"kind":"camera","device":"/dev/video0","width":1280,"height":720,"fps":15},
 "model_dir":"/absolute/path/to/models"}
```

`model_dir` must be an absolute path; a missing directory is refused. When it
is omitted the engine reads `JAWNOS_VISION_MODEL_DIR` if that is set.
`vision_status` reports `model_dir` and whether this binary carries the TFLite
runtime (`tflite`).

The hand pipeline is wired behind the motion gate. It expects these four
extracted files in `model_dir`:

```text
hand_detector.tflite
hand_landmarks_detector.tflite
gesture_embedder.tflite
canned_gesture_classifier.tflite
```

The bundled `public/js/vendor/mediapipe/gesture_recognizer.task` (Apache-2.0,
unmodified; `docs/THIRD-PARTY.md`) carries all four in its two nested `.task`
bundles; no Colab or conversion is needed:

```sh
unzip -o public/js/vendor/mediapipe/gesture_recognizer.task -d /tmp/vision-bundle
mkdir -p "$MODEL_DIR"
unzip -o /tmp/vision-bundle/hand_landmarker.task -d "$MODEL_DIR"
unzip -o /tmp/vision-bundle/hand_gesture_recognizer.task -d "$MODEL_DIR"
```

The pipeline runs palm detection (192×192, 2016 SSD anchors, weighted NMS),
projects each palm ROI through the 224×224 hand landmark model (21 landmarks,
world landmarks, handedness and presence), then runs the gesture embedder and
canned classifier. It keeps the same 21-point hand indices the browser helpers
already use and the classifier’s metadata label order (`None`, `Closed_Fist`,
`Open_Palm`, `Pointing_Up`, `Thumb_Down`, `Thumb_Up`, `Victory`, `ILoveYou`).
While a hand is tracked the palm detector is skipped: the landmark model
follows the previous landmarks’ expanded box (`hand_landmark_roi`) and the
palm pass runs again only when tracking is lost or every 700 ms (to pick up a
second hand or re-centre). With no hand in view, the palm detector alone runs
at ~5 Hz during the 1.5 s tail after motion (and on the first frame).

The face pipeline expects two more files in the same `model_dir`:

```text
face_detector.tflite
face_landmarks_detector.tflite
```

They are the two models inside MediaPipe's Face Landmarker task bundle
(Apache-2.0, unmodified):

```sh
curl -Lo /tmp/face_landmarker.task \
  https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task
unzip -o /tmp/face_landmarker.task face_detector.tflite face_landmarks_detector.tflite -d "$MODEL_DIR"
```

The face pipeline runs the 128×128 short-range detector (896 SSD anchors,
weighted NMS), expands the detection 1.5× with the observer's eye line level,
and runs the 256×256 landmark model (478 landmarks with iris and the face
presence logit). One face pass yields the detector box, eye-contour centroids,
iris centres, nose tip, mouth centre and the mouth openness/raise metrics, plus
the eye-reading gaze features (the dark-pupil centroid inside the inset
eye-contour polygon and the nose-tip head pose). The face pass is paced at
4 Hz continuously because eyes and blinks do not trip the luma motion gate;
the hand pipeline stays motion-gated, tracking a seen hand at ~10 Hz (the
page’s gesture loop polls at 8 Hz) and otherwise running the palm detector at
~5 Hz during the 1.5 s tail after motion. A page’s training hold
(`vision_hold`, clamped to 30 s) keeps the hand pass awake across that tail,
so a held-still gesture keeps producing fresh `hand_sample` counts.

## CPU budget

One thread per model (`LiteRtSetCpuOptionsNumThread`) and one shared capture:

- the palm detector is the dearest model (~14 ms/invoke on a laptop-class CPU),
  so it runs only to acquire or refresh a hand; tracking runs the 9.5 ms
  landmark model alone;
- the face landmarker (~7 ms at 4 Hz) is the always-on floor beside capture;
  with no face only the ~1.4 ms detector runs;
- `sample_roi` walks the frame rows directly with an affine step per output
  pixel (about 2× faster than the checked per-tap lookup);
- the camera’s v4l2 driver only picks the nearest discrete mode, so the
  capture filters to the requested fps (`-vf fps=…`); a 10 fps request on a
  15/30 camera no longer runs at 15 fps.

Measured on the laptop with the page’s gesture loop running (640×480 @ 10 fps,
face present, a held gesture): 13.5 % of one core (engine 9.5 %, ffmpeg capture
4 %), down from 27 % before tracking and pacing (engine 22 %). A still scene
with no motion is the face pass plus capture alone.

The browser wiring and the native face-profile path are the next slice.

## Compatibility to plan for

- Enrolled faces are 128-D descriptors from face-api’s `faceRecognitionNet`.
  A different recognition model changes the vector space; either run the same
  model natively (one-time conversion) or re-enrol the owner’s profile.
- Gaze calibration (`jawnos_eye_gaze_cal_v2`, browser `localStorage`) is built
  on face-api’s 68 landmarks and eye pixels. The native face pass computes the
  same eye-reading and head-pose features from MediaPipe’s eye-contour and
  nose-tip landmarks, so a v3 calibration (one recalibration) replaces the
  browser-only v2 coefficients.
- The browser camera path remains the fallback until the native models match
  the gesture and gaze behaviour and the engine camera owns the device.

## Actions

- `vision_start` — subscribe the vision worker to the shared camera capture at
  the source’s mode; starts the motion gate and records the model directory
  (the client’s `video_engine_vision_start` forwards an optional `model_dir`).
- `vision_stop` — stop the worker; the capture stops when the last subscriber
  (Studio or vision) leaves.
- `vision_status` — `running`, capture shape, `frames`, `motion_frames`,
  `motion`, `hand_hold`, last `error`, `model_dir`, `tflite`, the hand pipeline’s `models`,
  `model_error`, `hands`, `gesture`, `gesture_score` and `hand_landmarks`
  (up to two hands’ 21 normalized points each), and the face pipeline’s
  `face`, `face_presence`, `face_features` (`rect`, `eyes`, `iris`, `nose`,
  `mouth`, `mouth_open`, `mouth_raise`), `face_gaze` (`ex`, `ey`, `yaw`,
  `pitch`, `scale`), `face_models`, `face_error`, `hand_sample` and
  `face_sample`. The sample counters count completed inferences; the page
  skips a status whose sample it has already processed, so a cached result
  cannot confirm a gesture twice or re-fire it after its cooldown.
- `vision_frame` — one packed RGBA camera frame (`width`, `height`, `format`,
  `b64`) from the running worker, for the page’s browser face check while the
  engine owns the camera (one device cannot be opened twice).
- `vision_hold` — a bounded lease (`ms`, 0..30000; 0 releases) that keeps the
  motion-gated hand pass awake while gesture training holds a pose still; the
  page posts it through `POST /manager/vision/hold`.

## Page wiring (engine first, browser fallback)

`face_tracking.js` owns the one camera session (`jawnosFaceGate.session(ms)`).
When the engine vision worker can start (models installed, camera free) the
gate starts it (`POST /manager/vision/start`), waits for `models` and
`face_models`, and the gesture loop (`guide_feedback.js`) and gaze loop
(`gaze_tracking.js`) read `GET /manager/vision/status` — hand landmarks and
gesture, face features and eye-reading gaze — instead of running MediaPipe
WebGL or face-api on a browser stream. Studio's channel camera uses the same
hub through `camera_watch_start` and `/manager/studio/camera`, so Studio's
monitor, tiles and recording and the vision worker share one capture; the
engine adds an explicit busy sentence when another application holds the
device. The browser face check still runs for
the owner profile: `GET /manager/vision/frame` returns a packed RGBA frame
from the worker’s camera hub, and face-api runs on that canvas. When the engine
is absent, was built without the runtime, the models are missing or the camera
is busy, the gate falls back to the browser `getUserMedia` stream and the
original loops.

The page-facing routes are `GET /manager/vision/status`,
`POST /manager/vision/start`, `POST /manager/vision/stop` and
`GET /manager/vision/frame`; start chooses the server-side model directory
(`JAWNOS_VISION_MODEL_DIR`, else `perl/video/vision-models`) and reuses an
active capture’s device and mode.
