# Vision engine — eye gaze and gestures in the native camera path

> **Status:** optional `vision` runtime scaffold. The shared camera hub and the
> motion gate are in `jawn-video` (`src/camera.rs`, `src/vision.rs`); the
> TensorFlow Lite C API binding is behind `--features vision`. The default
> build links nothing new and every machine keeps the browser path.

## Why TensorFlow Lite

The gaze and gesture models are MediaPipe models, published as TensorFlow Lite
graphs (`.tflite`, sometimes inside a `.task` bundle). TFLite with XNNPACK is
the runtime those models are built for:

- no training or Colab run is needed — Google publishes the models;
- no model conversion step stands between the model and the runtime;
- XNNPACK is the CPU fast path for the small CNN graphs these tasks use.

ONNX Runtime is already in the tree for audio (sherpa/piper), but the
MediaPipe models would need conversion and a parity pass. The framework
difference is secondary to the real CPU levers: a low capture rate, a
downscaled luma gate, one shared capture, one face pass, int8/fp16 models and
hands only on motion.

## Build

The feature is opt-in, in the same shape as `sherpa` in the audio engine:

```sh
export TFLITE_LIB_DIR=/path/to/libtensorflowlite_c-directory
perl scripts/build_video.pl --features vision
```

`TFLITE_LIB_DIR` must contain `libtensorflowlite_c.so` (or a versioned/dylib
equivalent), built with XNNPACK enabled. A build without XNNPACK still runs on
the standard CPU kernels, but is slower; verify the delegate symbol with:

```sh
nm -D "$TFLITE_LIB_DIR/libtensorflowlite_c.so" | grep TfLiteXNNPackDelegateCreate
```

`build_video.pl` stages the TensorFlow Lite shared libraries beside
`perl/video/jawn-video`, and `build.rs` adds `$ORIGIN` to its rpath. A missing
`TFLITE_LIB_DIR` or library fails loudly when `vision` was requested; the
default build (`serve,remote`, plus `gst` when available) is unchanged and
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
On the current slice it runs at most ~10 Hz during the 1.5 s tail after
motion (and on the first frame).

The face landmarker and gaze path are the next slice; the canonical face asset
is Apache-2.0:

- Face Landmarker:
  `https://storage.googleapis.com/mediapipe-models/face_landmarker/face_landmarker/float16/1/face_landmarker.task`

## Compatibility to plan for

- Enrolled faces are 128-D descriptors from face-api’s `faceRecognitionNet`.
  A different recognition model changes the vector space; either run the same
  model natively (one-time conversion) or re-enrol the owner’s profile.
- Gaze calibration (`jawnos_eye_gaze_cal_v2`, browser `localStorage`) is built
  on face-api’s 68 landmarks and eye pixels. MediaPipe FaceMesh gives 468
  landmarks, so the native path needs a mapped 68-point subset or a v3
  calibration and one recalibration.
- The browser camera path remains the fallback until the native models match
  the gesture and gaze behaviour and the engine camera owns the device.

## Actions

- `vision_start` — subscribe the vision worker to the shared camera capture at
  the source’s mode; starts the motion gate and records the model directory.
- `vision_stop` — stop the worker; the capture stops when the last subscriber
  (Studio or vision) leaves.
- `vision_status` — `running`, capture shape, `frames`, `motion_frames`,
  `motion`, last `error`, `model_dir`, `tflite`, and the hand pipeline’s
  `models`, `model_error`, `hands`, `gesture` and `gesture_score`.
