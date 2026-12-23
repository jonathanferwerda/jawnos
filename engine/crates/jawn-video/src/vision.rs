//! The always-on vision camera consumer.
//!
//! The gaze and gesture models will sit behind a cheap first stage: a
//! downscaled luma frame-difference gate that decides whether the picture
//! changed enough to wake the heavier work. This worker is the camera-hub
//! subscriber for that path, so the Studio program source and vision share the
//! one physical capture. Keeping the gate here, separate from the models, makes
//! the always-on cost measurable and lets each later model join a frame stream
//! that is already open.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use crate::camera::CameraHub;
use crate::source::{FrameRate, Source};
use crate::vision_face::{FaceFeatures, FaceResult, GazeFeatures};
use crate::Frame;

/// The downscaled luma grid the motion gate compares.
const GRID_W: u32 = 32;
const GRID_H: u32 = 24;

/// Mean absolute luma difference (0-255) from the previous frame that counts as
/// motion. A still camera sits well below this; a moving hand or head crosses it.
const MOTION_THRESHOLD: f32 = 1.5;

/// The face pass runs at most 4 Hz, continuously: eyes and blinks move too
/// little for the luma gate, so gaze and head gestures need a steady sample.
const FACE_INTERVAL: Duration = Duration::from_millis(250);

/// How long after motion the hand pipeline keeps sampling before going quiet.
const HAND_MOTION_TAIL: Duration = Duration::from_millis(1500);

/// The longest a page may hold the hand pass awake for training. Bounded so a
/// forgotten lease cannot keep the always-on hand model running indefinitely.
pub const VISION_HAND_HOLD_MAX_MS: u64 = 30_000;

/// The hand pass while a hand is tracked: at most ~10 Hz (the page polls at
/// 8 Hz). With a tracked hand the pipeline runs only the landmark model, so
/// this is the steady cost of a gesture.
const HAND_INTERVAL: Duration = Duration::from_millis(90);

/// With no hand in view only the palm detector runs; pacing it at ~5 Hz keeps
/// a moving scene cheap while a hand entering still shows up within a frame or
/// two.
const PALM_INTERVAL: Duration = Duration::from_millis(180);

/// What one vision worker is watching.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VisionConfig {
    /// The V4L2 device node.
    pub device: PathBuf,
    /// Capture width (the mode must match any other subscriber on the device).
    pub width: u32,
    /// Capture height.
    pub height: u32,
    /// Capture rate.
    pub fps: FrameRate,
    /// The directory holding the `.tflite` vision models, when configured.
    pub model_dir: Option<PathBuf>,
}

/// The vision worker's live counters.
#[derive(Clone, Debug, PartialEq)]
pub struct VisionStatus {
    /// True while the capture thread is alive.
    pub running: bool,
    /// The device being watched.
    pub device: PathBuf,
    /// Capture width.
    pub width: u32,
    /// Capture height.
    pub height: u32,
    /// Capture rate.
    pub fps: FrameRate,
    /// Frames examined since the worker started.
    pub frames: u64,
    /// Frames the motion gate marked as changed.
    pub motion_frames: u64,
    /// Whether the most recent frame differed from the one before it.
    pub motion: bool,
    /// Whether a page's training hold is keeping the hand pass awake now.
    pub hand_hold: bool,
    /// The last capture error, if the source ended or failed.
    pub error: Option<String>,
    /// The configured model directory, when one was named.
    pub model_dir: Option<PathBuf>,
    /// Whether this binary was built with the TFLite vision runtime.
    pub tflite: bool,
    /// Hands detected in the latest inference.
    pub hands: u32,
    /// The first hand's gesture in the latest inference.
    pub gesture: Option<String>,
    /// The first hand's gesture score.
    pub gesture_score: f32,
    /// Up to two hands' 21 normalized landmark points each, in model order.
    pub hand_landmarks: Vec<Vec<[f32; 2]>>,
    /// Hand inferences completed since the worker started; a page uses this
    /// to skip a cached status it has already processed.
    pub hand_sample: u64,
    /// Whether the hand models loaded and are running.
    pub models: bool,
    /// Why the hand models could not load or run, when one failed.
    pub model_error: Option<String>,
    /// Whether a face is present in the latest face inference.
    pub face: bool,
    /// The latest face presence probability.
    pub face_presence: f32,
    /// The latest face's box, eyes, iris, nose, mouth and mouth metrics.
    pub face_features: Option<FaceFeatures>,
    /// The latest face's eye-reading gaze features.
    pub face_gaze: Option<GazeFeatures>,
    /// Face inferences completed since the worker started.
    pub face_sample: u64,
    /// Whether the face models loaded and are running.
    pub face_models: bool,
    /// Why the face models could not load or run, when one failed.
    pub face_error: Option<String>,
}

struct VisionInner {
    frames: u64,
    motion_frames: u64,
    motion: bool,
    hand_hold_until: Option<Instant>,
    running: bool,
    error: Option<String>,
    hands: u32,
    gesture: Option<String>,
    gesture_score: f32,
    hand_landmarks: Vec<Vec<[f32; 2]>>,
    hand_sample: u64,
    models: bool,
    model_error: Option<String>,
    face: bool,
    face_presence: f32,
    face_features: Option<FaceFeatures>,
    face_gaze: Option<GazeFeatures>,
    face_sample: u64,
    face_models: bool,
    face_error: Option<String>,
}

struct VisionState {
    inner: Mutex<VisionInner>,
    snapshot: Mutex<SnapshotState>,
}

/// One packed RGBA frame for the page's browser face check.
#[derive(Clone, Debug, PartialEq)]
pub struct VisionSnapshot {
    pub width: u32,
    pub height: u32,
    pub data: Vec<u8>,
}

struct SnapshotState {
    requested: bool,
    frame: Option<VisionSnapshot>,
}

impl VisionState {
    fn new() -> Self {
        Self {
            inner: Mutex::new(VisionInner {
                frames: 0,
                motion_frames: 0,
                motion: false,
                hand_hold_until: None,
                running: true,
                error: None,
                hands: 0,
                gesture: None,
                gesture_score: 0.0,
                hand_landmarks: Vec::new(),
                hand_sample: 0,
                models: false,
                model_error: None,
                face: false,
                face_presence: 0.0,
                face_features: None,
                face_gaze: None,
                face_sample: 0,
                face_models: false,
                face_error: None,
            }),
            snapshot: Mutex::new(SnapshotState {
                requested: false,
                frame: None,
            }),
        }
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// A vision consumer on the shared camera capture.
pub struct VisionWorker {
    config: VisionConfig,
    state: Arc<VisionState>,
    stop: Arc<AtomicBool>,
}

impl VisionWorker {
    /// Subscribe to `hub` at the config's mode and start the motion gate.
    pub fn start(hub: CameraHub, config: VisionConfig) -> Result<Self, String> {
        if let Some(dir) = &config.model_dir {
            if !dir.is_dir() {
                return Err(format!(
                    "the vision model directory {} does not exist",
                    dir.display()
                ));
            }
            if !cfg!(feature = "vision") {
                return Err(
                    "this video engine was built without the vision feature; rebuild with --features vision and LITERT_LIB_DIR (docs/vision-engine.md)"
                        .to_string(),
                );
            }
        }
        let mut source = hub.subscribe(&config.device, config.width, config.height, config.fps)?;
        let state = Arc::new(VisionState::new());
        let stop = Arc::new(AtomicBool::new(false));
        let thread_state = Arc::clone(&state);
        let thread_stop = Arc::clone(&stop);
        let model_dir = config.model_dir.clone();
        let spawned = thread::Builder::new()
            .name("vision-camera".to_string())
            .spawn(move || {
                let mut runtime = HandRuntime::load(model_dir.as_deref());
                let mut face_runtime = FaceRuntime::load(model_dir.as_deref());
                {
                    let mut inner = lock(&thread_state.inner);
                    inner.models = runtime.ready;
                    if let Some(error) = runtime.error.clone() {
                        inner.model_error = Some(error);
                    }
                    inner.face_models = face_runtime.ready;
                    if let Some(error) = face_runtime.error.clone() {
                        inner.face_error = Some(error);
                    }
                }
                let outcome = watch_frames(
                    &mut source,
                    &thread_state,
                    &thread_stop,
                    &mut runtime,
                    &mut face_runtime,
                );
                let mut inner = lock(&thread_state.inner);
                inner.running = false;
                inner.motion = false;
                if let Some(error) = outcome {
                    inner.error = Some(error);
                }
            });
        if let Err(error) = spawned {
            return Err(format!("could not start the vision camera: {error}"));
        }
        Ok(Self {
            config,
            state,
            stop,
        })
    }

    /// The worker's configuration and counters.
    pub fn status(&self) -> VisionStatus {
        let inner = lock(&self.state.inner);
        VisionStatus {
            running: inner.running,
            device: self.config.device.clone(),
            width: self.config.width,
            height: self.config.height,
            fps: self.config.fps,
            frames: inner.frames,
            motion_frames: inner.motion_frames,
            motion: inner.motion,
            hand_hold: inner
                .hand_hold_until
                .map(|until| Instant::now() < until)
                .unwrap_or(false),
            error: inner.error.clone(),
            model_dir: self.config.model_dir.clone(),
            tflite: cfg!(feature = "vision"),
            hands: inner.hands,
            gesture: inner.gesture.clone(),
            gesture_score: inner.gesture_score,
            hand_landmarks: inner.hand_landmarks.clone(),
            hand_sample: inner.hand_sample,
            models: inner.models,
            model_error: inner.model_error.clone(),
            face: inner.face,
            face_presence: inner.face_presence,
            face_features: inner.face_features.clone(),
            face_gaze: inner.face_gaze.clone(),
            face_sample: inner.face_sample,
            face_models: inner.face_models,
            face_error: inner.face_error.clone(),
        }
    }

    /// Ask the capture loop to stop. The source is released on its next frame
    /// boundary, which also stops the shared capture when no one else holds it.
    pub fn stop(&self) {
        self.stop.store(true, Ordering::SeqCst);
    }

    /// Keep the hand pipeline awake for `ms` milliseconds (0 releases it).
    /// Training a held gesture needs fresh samples after the motion tail has
    /// gone quiet; the lease is clamped to [`VISION_HAND_HOLD_MAX_MS`].
    pub fn hold_hands(&self, ms: u64) {
        let mut inner = lock(&self.state.inner);
        if ms == 0 {
            inner.hand_hold_until = None;
        } else {
            let bounded = ms.min(VISION_HAND_HOLD_MAX_MS);
            inner.hand_hold_until = Some(Instant::now() + Duration::from_millis(bounded));
        }
    }

    /// Ask the worker for the next camera frame as packed RGBA, waiting up to
    /// `timeout` for it. Used by the page's browser face check when the engine
    /// owns the camera (the device cannot be opened twice).
    pub fn snapshot(&self, timeout: Duration) -> Result<VisionSnapshot, String> {
        {
            let mut snap = lock(&self.state.snapshot);
            snap.frame = None;
            snap.requested = true;
        }
        let deadline = Instant::now() + timeout;
        loop {
            let frame = {
                let mut snap = lock(&self.state.snapshot);
                snap.frame.take()
            };
            if let Some(frame) = frame {
                return Ok(frame);
            }
            let (running, error) = {
                let inner = lock(&self.state.inner);
                (inner.running, inner.error.clone())
            };
            if !running {
                return Err(error
                    .unwrap_or_else(|| "the vision camera is not running".to_string()));
            }
            if Instant::now() >= deadline {
                return Err("the vision camera did not supply a frame in time".to_string());
            }
            thread::sleep(Duration::from_millis(2));
        }
    }
}

impl Drop for VisionWorker {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Whether the hand pipeline runs on this frame: during the motion tail, or
/// while a page's bounded training hold is awake.
fn hand_pass_active(held: bool, last_motion: Option<Instant>, now: Instant) -> bool {
    held || last_motion
        .map(|at| now.saturating_duration_since(at) <= HAND_MOTION_TAIL)
        .unwrap_or(false)
}

fn watch_frames(
    source: &mut crate::camera::CameraSubscriber,
    state: &Arc<VisionState>,
    stop: &Arc<AtomicBool>,
    runtime: &mut HandRuntime,
    face_runtime: &mut FaceRuntime,
) -> Option<String> {
    let mut previous: Option<Vec<u8>> = None;
    let mut last_hands: Option<Instant> = None;
    let mut last_face: Option<Instant> = None;
    let mut last_motion: Option<Instant> = None;
    let mut hand_present = false;
    while !stop.load(Ordering::SeqCst) {
        match source.next_frame() {
            Ok(Some(frame)) => {
                capture_snapshot_if_wanted(state, &frame);
                let grid = luma_grid(&frame);
                let moving = match &previous {
                    Some(prev) => mean_abs_diff(prev, &grid) >= MOTION_THRESHOLD,
                    // The first frame has no earlier picture to differ from;
                    // treat it as changed so a face already present wakes up.
                    None => true,
                };
                previous = Some(grid);
                let held = {
                    let mut inner = lock(&state.inner);
                    inner.frames = inner.frames.saturating_add(1);
                    inner.motion = moving;
                    if moving {
                        inner.motion_frames = inner.motion_frames.saturating_add(1);
                    }
                    match inner.hand_hold_until {
                        Some(until) if Instant::now() < until => true,
                        Some(_) => {
                            inner.hand_hold_until = None;
                            false
                        }
                        None => false,
                    }
                };
                let now = Instant::now();
                if moving {
                    last_motion = Some(now);
                }
                // The landmark models run at most ~10 Hz, and only during the
                // 1.5 s tail after motion (or the first frame) unless a page's
                // bounded hold keeps the hand pass awake for gesture training;
                // a still scene costs the luma diff alone. A tracked hand
                // skips the palm detector; with no hand in view the palm pass
                // is paced slower.
                let active = hand_pass_active(held, last_motion, now);
                let hand_interval = if hand_present {
                    HAND_INTERVAL
                } else {
                    PALM_INTERVAL
                };
                let due = last_hands
                    .map(|at| at.elapsed() >= hand_interval)
                    .unwrap_or(true);
                if active && due && runtime.ready {
                    last_hands = Some(Instant::now());
                    match runtime.detect(&frame) {
                        Ok(Some(hand)) => {
                            hand_present = hand.hands > 0;
                            let mut inner = lock(&state.inner);
                            inner.hands = hand.hands;
                            inner.gesture = hand.gesture;
                            inner.gesture_score = hand.gesture_score;
                            inner.hand_landmarks = hand.landmarks;
                            inner.hand_sample = inner.hand_sample.saturating_add(1);
                            inner.model_error = None;
                        }
                        Ok(None) => {}
                        Err(error) => {
                            lock(&state.inner).model_error = Some(error);
                        }
                    }
                }
                // The face pass is independent of the motion gate: at 4 Hz a
                // still face keeps its gaze and head-gesture samples fresh.
                let face_due = last_face
                    .map(|at| at.elapsed() >= FACE_INTERVAL)
                    .unwrap_or(true);
                if face_due && face_runtime.ready {
                    last_face = Some(Instant::now());
                    match face_runtime.detect(&frame) {
                        Ok(Some(face)) => {
                            let mut inner = lock(&state.inner);
                            inner.face = true;
                            inner.face_presence = face.presence;
                            inner.face_features = Some(face.features);
                            inner.face_gaze = face.gaze;
                            inner.face_sample = inner.face_sample.saturating_add(1);
                            inner.face_error = None;
                        }
                        Ok(None) => {
                            let mut inner = lock(&state.inner);
                            inner.face = false;
                            inner.face_presence = 0.0;
                            inner.face_features = None;
                            inner.face_gaze = None;
                            inner.face_sample = inner.face_sample.saturating_add(1);
                        }
                        Err(error) => {
                            lock(&state.inner).face_error = Some(error);
                        }
                    }
                }
            }
            Ok(None) => return Some("the camera source ended".to_string()),
            Err(error) => return Some(error.to_string()),
        }
    }
    None
}

/// The hand/gesture model runtime, or a ready=false shell when no model
/// directory was configured or this build has no TFLite feature.
struct HandRuntime {
    #[cfg(feature = "vision")]
    pipeline: Option<crate::vision_hands_model::HandPipeline>,
    ready: bool,
    error: Option<String>,
}

impl HandRuntime {
    fn load(dir: Option<&std::path::Path>) -> Self {
        #[cfg(feature = "vision")]
        {
            let Some(dir) = dir else {
                return Self {
                    pipeline: None,
                    ready: false,
                    error: None,
                };
            };
            match crate::vision_hands_model::HandPipeline::load(dir, 1) {
                Ok(pipeline) => Self {
                    pipeline: Some(pipeline),
                    ready: true,
                    error: None,
                },
                Err(error) => Self {
                    pipeline: None,
                    ready: false,
                    error: Some(error),
                },
            }
        }
        #[cfg(not(feature = "vision"))]
        {
            let _ = dir;
            Self {
                ready: false,
                error: None,
            }
        }
    }

    /// Run the hand pipeline; returns the hand count, first gesture and the
    /// hands' normalized 21-point landmarks.
    fn detect(&mut self, frame: &Frame) -> Result<Option<HandFrame>, String> {
        #[cfg(feature = "vision")]
        {
            let Some(pipeline) = self.pipeline.as_mut() else {
                return Ok(None);
            };
            let hands = pipeline.detect(frame)?;
            let count = hands.len() as u32;
            let (gesture, score) = hands
                .first()
                .map(|(_, gesture)| (Some(gesture.label.to_string()), gesture.score))
                .unwrap_or((None, 0.0));
            let landmarks = hands
                .iter()
                .map(|(hand, _)| hand.landmarks.iter().map(|p| [p[0], p[1]]).collect())
                .collect();
            Ok(Some(HandFrame {
                hands: count,
                gesture,
                gesture_score: score,
                landmarks,
            }))
        }
        #[cfg(not(feature = "vision"))]
        {
            let _ = frame;
            Ok(None)
        }
    }
}

struct HandFrame {
    hands: u32,
    gesture: Option<String>,
    gesture_score: f32,
    landmarks: Vec<Vec<[f32; 2]>>,
}

/// The face landmarker runtime, or a ready=false shell when no model
/// directory was configured or this build has no TFLite feature.
struct FaceRuntime {
    #[cfg(feature = "vision")]
    pipeline: Option<crate::vision_face_model::FacePipeline>,
    ready: bool,
    error: Option<String>,
}

impl FaceRuntime {
    fn load(dir: Option<&std::path::Path>) -> Self {
        #[cfg(feature = "vision")]
        {
            let Some(dir) = dir else {
                return Self {
                    pipeline: None,
                    ready: false,
                    error: None,
                };
            };
            match crate::vision_face_model::FacePipeline::load(dir, 1) {
                Ok(pipeline) => Self {
                    pipeline: Some(pipeline),
                    ready: true,
                    error: None,
                },
                Err(error) => Self {
                    pipeline: None,
                    ready: false,
                    error: Some(error),
                },
            }
        }
        #[cfg(not(feature = "vision"))]
        {
            let _ = dir;
            Self {
                ready: false,
                error: None,
            }
        }
    }

    fn detect(&mut self, frame: &Frame) -> Result<Option<FaceResult>, String> {
        #[cfg(feature = "vision")]
        {
            let Some(pipeline) = self.pipeline.as_mut() else {
                return Ok(None);
            };
            pipeline.detect(frame)
        }
        #[cfg(not(feature = "vision"))]
        {
            let _ = frame;
            Ok(None)
        }
    }
}

fn capture_snapshot_if_wanted(state: &Arc<VisionState>, frame: &Frame) {
    let mut snap = lock(&state.snapshot);
    if !snap.requested {
        return;
    }
    let width = frame.width();
    let height = frame.height();
    let row_bytes = width as usize * 4;
    let mut data = Vec::with_capacity(row_bytes * height as usize);
    for y in 0..height {
        let row = frame.row(y);
        let take = row_bytes.min(row.len());
        data.extend_from_slice(&row[..take]);
        if take < row_bytes {
            data.resize(data.len() + (row_bytes - take), 0);
        }
    }
    snap.frame = Some(VisionSnapshot {
        width,
        height,
        data,
    });
    snap.requested = false;
}

fn luma_grid(frame: &Frame) -> Vec<u8> {
    let width = frame.width().max(1);
    let height = frame.height().max(1);
    let mut grid = vec![0u8; (GRID_W * GRID_H) as usize];
    for y in 0..GRID_H {
        let sy = (y * height) / GRID_H;
        for x in 0..GRID_W {
            let sx = (x * width) / GRID_W;
            let px = frame.pixel(sx.min(width - 1), sy.min(height - 1)).unwrap_or([0, 0, 0, 255]);
            grid[(y * GRID_W + x) as usize] =
                ((54u32 * px[0] as u32 + 183u32 * px[1] as u32 + 19u32 * px[2] as u32) >> 8) as u8;
        }
    }
    grid
}

fn mean_abs_diff(a: &[u8], b: &[u8]) -> f32 {
    if a.is_empty() || a.len() != b.len() {
        return 0.0;
    }
    let sum: u64 = a
        .iter()
        .zip(b)
        .map(|(left, right)| (*left as i32 - *right as i32).unsigned_abs() as u64)
        .sum();
    sum as f32 / a.len() as f32
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;
    use std::time::{Duration, Instant};

    struct PacedSource {
        width: u32,
        height: u32,
        fps: FrameRate,
        delay: Duration,
        index: u64,
    }

    impl Source for PacedSource {
        fn name(&self) -> &'static str {
            "camera"
        }

        fn next_frame(&mut self) -> Result<Option<Frame>, crate::SourceError> {
            thread::sleep(self.delay);
            let mut frame = Frame::new(
                self.width,
                self.height,
                self.fps.frame_duration_ns(self.index),
            );
            let value = if self.index % 2 == 0 { 20 } else { 220 };
            frame.set_pixel(0, 0, [value, value, value, 255]);
            self.index += 1;
            Ok(Some(frame))
        }

        fn describe(&self) -> crate::SourceInfo {
            crate::SourceInfo {
                format: crate::PixelFormat::Rgba8,
                width: self.width,
                height: self.height,
                fps: self.fps,
                frame_count: None,
            }
        }
    }

    fn wait_for_frames(worker: &VisionWorker, want: u64) -> VisionStatus {
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline {
            let status = worker.status();
            if status.frames >= want {
                return status;
            }
            thread::sleep(Duration::from_millis(2));
        }
        panic!("vision saw {} frames", worker.status().frames);
    }

    fn wait_until_stopped(worker: &VisionWorker) {
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline {
            if !worker.status().running {
                return;
            }
            thread::sleep(Duration::from_millis(2));
        }
        panic!("vision worker did not stop");
    }

    fn hub_with_counter(opens: Arc<AtomicUsize>) -> CameraHub {
        CameraHub::with_opener(Arc::new(move |_device, width, height, fps| {
            opens.fetch_add(1, Ordering::SeqCst);
            Ok(Box::new(PacedSource {
                width,
                height,
                fps,
                delay: Duration::from_millis(2),
                index: 0,
            }) as Box<dyn Source>)
        }))
    }

    #[test]
    fn vision_shares_the_studio_capture_on_one_device() {
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_with_counter(Arc::clone(&opens));
        let config = VisionConfig {
            device: PathBuf::from("/dev/fake0"),
            width: 4,
            height: 4,
            fps: FrameRate::hz(100),
            model_dir: None,
        };
        let worker = VisionWorker::start(hub.clone(), config.clone()).expect("vision starts");
        let mut studio = hub
            .subscribe(&config.device, config.width, config.height, config.fps)
            .expect("studio shares the capture");
        let status = wait_for_frames(&worker, 2);
        assert!(status.running, "worker is running");
        assert!(status.motion, "alternating frames are motion");
        assert!(status.motion_frames >= 2);
        assert_eq!(opens.load(Ordering::SeqCst), 1, "one physical capture");
        assert_eq!(hub.active()[0].subscribers, 2, "vision and studio both subscribed");
        let _ = studio.next_frame().expect("frame").expect("studio frame");
        drop(studio);
        assert_eq!(hub.active()[0].subscribers, 1, "studio left, vision stays");
        worker.stop();
        wait_until_stopped(&worker);
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline && !hub.active().is_empty() {
            thread::sleep(Duration::from_millis(2));
        }
        assert!(hub.active().is_empty(), "the capture stops with the last subscriber");
    }

    #[test]
    fn snapshot_returns_the_next_packed_frame() {
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_with_counter(Arc::clone(&opens));
        let config = VisionConfig {
            device: PathBuf::from("/dev/fake0"),
            width: 4,
            height: 4,
            fps: FrameRate::hz(100),
            model_dir: None,
        };
        let worker = VisionWorker::start(hub, config).expect("vision starts");
        let frame = worker
            .snapshot(Duration::from_secs(1))
            .expect("a frame arrives");
        assert_eq!(frame.width, 4);
        assert_eq!(frame.height, 4);
        assert_eq!(frame.data.len(), 4 * 4 * 4);
        assert!(
            frame.data[0] == 20 || frame.data[0] == 220,
            "pixel value {}",
            frame.data[0]
        );
        assert_eq!(frame.data[3], 255, "alpha is packed");
        worker.stop();
        wait_until_stopped(&worker);
    }

    #[test]
    fn a_still_frame_is_not_motion() {
        let still = Frame::new(64, 48, 0);
        let grid = luma_grid(&still);
        assert_eq!(mean_abs_diff(&grid, &grid), 0.0);
        assert!(mean_abs_diff(&grid, &grid) < MOTION_THRESHOLD);
        let mut one_pixel = Frame::new(64, 48, 0);
        one_pixel.set_pixel(0, 0, [255, 255, 255, 255]);
        assert!(mean_abs_diff(&grid, &luma_grid(&one_pixel)) < MOTION_THRESHOLD);
        let mut moved = Frame::new(64, 48, 0);
        for y in 0..48 {
            for x in 0..64 {
                moved.set_pixel(x, y, [200, 200, 200, 255]);
            }
        }
        assert!(mean_abs_diff(&grid, &luma_grid(&moved)) >= MOTION_THRESHOLD);
    }

    #[test]
    fn a_hand_hold_keeps_the_hand_pass_awake_and_is_visible_in_status() {
        let now = Instant::now();
        assert!(hand_pass_active(true, None, now), "a hold wakes a still scene");
        assert!(!hand_pass_active(false, None, now), "no motion and no hold stays quiet");
        assert!(hand_pass_active(
            false,
            Some(now - Duration::from_millis(200)),
            now
        ));
        assert!(!hand_pass_active(
            false,
            Some(now - Duration::from_millis(2000)),
            now
        ));
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_with_counter(Arc::clone(&opens));
        let config = VisionConfig {
            device: PathBuf::from("/dev/fake0"),
            width: 4,
            height: 4,
            fps: FrameRate::hz(100),
            model_dir: None,
        };
        let worker = VisionWorker::start(hub, config).expect("vision starts");
        let _ = wait_for_frames(&worker, 1);
        assert!(!worker.status().hand_hold, "no hold is armed by default");
        worker.hold_hands(5_000);
        assert!(worker.status().hand_hold, "a training hold is reported in status");
        worker.hold_hands(0);
        assert!(!worker.status().hand_hold, "releasing the hold clears it");
        worker.stop();
        wait_until_stopped(&worker);
    }
}
