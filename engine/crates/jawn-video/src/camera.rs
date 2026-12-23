//! One native camera capture, fanned out to every consumer.
//!
//! A camera device is exclusive: the Studio program source and the vision
//! worker both want the same physical frames, and the driver refuses a second
//! open. [`CameraHub`] owns one capture per device (the `FfmpegSource::camera`
//! child) and hands each subscriber a [`CameraSubscriber`] source over the
//! newest frame. The capture stops when the last subscriber leaves, so an
//! unused camera costs nothing.
//!
//! The hub is keyed by the device node and its mode. A second subscriber that
//! asks for the same device and mode shares the running capture; a different
//! mode is refused with the mode already open rather than silently opening a
//! second child or scaling the picture behind the caller's back.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread;
use std::time::Duration;

use crate::source::{FrameRate, Source, SourceError, SourceInfo};
use crate::{FfmpegSource, Frame, PixelFormat};

/// How long a subscriber waits for a frame before reporting a stalled camera.
const FRAME_WAIT: Duration = Duration::from_secs(5);

/// How long a new subscriber waits for a camera that is still closing.
const STOP_WAIT: Duration = Duration::from_millis(250);

/// How many times `subscribe` retries a slot whose capture is shutting down.
const STOP_RETRIES: u32 = 3;

pub(crate) type OpenCapture = Arc<
    dyn Fn(&Path, u32, u32, FrameRate) -> Result<Box<dyn Source>, SourceError> + Send + Sync,
>;

/// Lock a mutex, recovering from poison so one failed capture cannot poison
/// the hub for every other consumer.
fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// What one running camera capture is configured to produce.
#[derive(Clone, Debug, PartialEq, Eq)]
struct CameraConfig {
    device: PathBuf,
    width: u32,
    height: u32,
    fps: FrameRate,
}

impl CameraConfig {
    fn key(&self) -> String {
        self.device.to_string_lossy().into_owned()
    }

    fn mode(&self) -> String {
        format!(
            "{}x{}@{}/{}",
            self.width, self.height, self.fps.numerator, self.fps.denominator
        )
    }
}

/// A running capture, as reported to status callers.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CameraCapture {
    /// The device node.
    pub device: PathBuf,
    /// Capture width.
    pub width: u32,
    /// Capture height.
    pub height: u32,
    /// Capture rate.
    pub fps: FrameRate,
    /// How many sources are currently subscribed.
    pub subscribers: usize,
}

/// The newest frame and the capture's lifecycle shared with subscribers.
struct SlotState {
    inner: Mutex<SlotInner>,
    ready: Condvar,
    stop: AtomicBool,
}

struct SlotInner {
    latest: Option<Arc<Frame>>,
    seq: u64,
    error: Option<String>,
    subscribers: usize,
    running: bool,
}

impl SlotState {
    fn new() -> Self {
        Self {
            inner: Mutex::new(SlotInner {
                latest: None,
                seq: 0,
                error: None,
                subscribers: 0,
                running: false,
            }),
            ready: Condvar::new(),
            stop: AtomicBool::new(false),
        }
    }
}

struct CameraSlot {
    config: CameraConfig,
    state: Arc<SlotState>,
}

struct HubInner {
    slots: Mutex<BTreeMap<String, Arc<CameraSlot>>>,
    open: OpenCapture,
}

/// The per-device camera capture hub.
#[derive(Clone)]
pub struct CameraHub {
    inner: Arc<HubInner>,
}

impl CameraHub {
    /// A hub whose captures open the real V4L2 device through ffmpeg.
    pub fn new() -> Self {
        Self::with_opener(Arc::new(|device, width, height, fps| {
            FfmpegSource::camera(device, width, height, fps)
                .map(|source| Box::new(source) as Box<dyn Source>)
        }))
    }

    pub(crate) fn with_opener(open: OpenCapture) -> Self {
        Self {
            inner: Arc::new(HubInner {
                slots: Mutex::new(BTreeMap::new()),
                open,
            }),
        }
    }

    /// Subscribe to `device` at `width`x`height`, `fps`.
    ///
    /// The first subscriber starts the capture; a later subscriber with the
    /// same device and mode shares it. A different mode on an already-open
    /// device is refused with one sentence naming the open mode. Dropping the
    /// last subscriber stops the capture.
    pub fn subscribe(
        &self,
        device: &Path,
        width: u32,
        height: u32,
        fps: FrameRate,
    ) -> Result<CameraSubscriber, String> {
        if width == 0 || height == 0 {
            return Err("camera source needs a non-zero width and height".to_string());
        }
        let config = CameraConfig {
            device: device.to_path_buf(),
            width,
            height,
            fps,
        };
        let key = config.key();

        for _ in 0..STOP_RETRIES {
            let mut slots = lock(&self.inner.slots);
            if let Some(slot) = slots.get(&key).cloned() {
                let mut inner = lock(&slot.state.inner);
                if inner.subscribers > 0 {
                    if slot.config != config {
                        return Err(format!(
                            "camera {} is already open at {}",
                            config.device.display(),
                            slot.config.mode()
                        ));
                    }
                    inner.subscribers += 1;
                    drop(inner);
                    drop(slots);
                    return Ok(CameraSubscriber::new(
                        self.clone(),
                        key,
                        Arc::clone(&slot.state),
                        config,
                    ));
                }
                if inner.running {
                    // The last subscriber just left and the capture thread has
                    // not exited yet. Wait for its exit, then retry the slot.
                    drop(inner);
                    drop(slots);
                    let guard = lock(&slot.state.inner);
                    let _ = slot.state.ready.wait_timeout(guard, STOP_WAIT);
                    continue;
                }
                // A stale slot with no capture left; drop it and create fresh.
                drop(inner);
                slots.remove(&key);
            }

            let state = Arc::new(SlotState::new());
            {
                let mut inner = lock(&state.inner);
                inner.running = true;
                inner.subscribers = 1;
                inner.latest = None;
                inner.seq = 0;
                inner.error = None;
            }
            let slot = Arc::new(CameraSlot {
                config: config.clone(),
                state: Arc::clone(&state),
            });
            slots.insert(key.clone(), Arc::clone(&slot));

            let open = Arc::clone(&self.inner.open);
            let hub = Arc::clone(&self.inner);
            let thread_key = key.clone();
            let thread_slot = Arc::clone(&slot);
            let thread_state = Arc::clone(&state);
            let thread_config = config.clone();
            let spawned = thread::Builder::new()
                .name("camera-capture".to_string())
                .spawn(move || {
                    run_capture(
                        hub,
                        thread_key,
                        thread_slot,
                        thread_config,
                        open,
                        thread_state,
                    )
                });
            if let Err(error) = spawned {
                let mut inner = lock(&state.inner);
                inner.running = false;
                inner.subscribers = 0;
                drop(inner);
                slots.remove(&key);
                return Err(format!("could not start the camera capture: {error}"));
            }
            drop(slots);
            return Ok(CameraSubscriber::new(
                self.clone(),
                key,
                state,
                config,
            ));
        }
        Err(format!("camera {} is still closing", config.device.display()))
    }

    /// The captures currently running, in device order.
    pub fn active(&self) -> Vec<CameraCapture> {
        let slots = lock(&self.inner.slots);
        slots
            .iter()
            .map(|(_, slot)| {
                let inner = lock(&slot.state.inner);
                CameraCapture {
                    device: slot.config.device.clone(),
                    width: slot.config.width,
                    height: slot.config.height,
                    fps: slot.config.fps,
                    subscribers: inner.subscribers,
                }
            })
            .collect()
    }

    fn release(&self, key: &str, state: &Arc<SlotState>) {
        let mut slots = lock(&self.inner.slots);
        let mut inner = lock(&state.inner);
        inner.subscribers = inner.subscribers.saturating_sub(1);
        let last = inner.subscribers == 0;
        if last {
            state.stop.store(true, Ordering::SeqCst);
        }
        let running = inner.running;
        drop(inner);
        if last && !running {
            if let Some(existing) = slots.get(key) {
                if Arc::ptr_eq(&existing.state, state) {
                    slots.remove(key);
                }
            }
        }
        drop(slots);
        state.ready.notify_all();
    }
}

impl Default for CameraHub {
    fn default() -> Self {
        Self::new()
    }
}

/// One subscriber's source over a shared camera capture.
pub struct CameraSubscriber {
    hub: CameraHub,
    key: String,
    state: Arc<SlotState>,
    config: CameraConfig,
    last_seq: u64,
    index: u64,
}

impl CameraSubscriber {
    fn new(
        hub: CameraHub,
        key: String,
        state: Arc<SlotState>,
        config: CameraConfig,
    ) -> Self {
        Self {
            hub,
            key,
            state,
            config,
            last_seq: 0,
            index: 0,
        }
    }
}

impl Source for CameraSubscriber {
    fn name(&self) -> &'static str {
        "camera"
    }

    fn next_frame(&mut self) -> Result<Option<Frame>, SourceError> {
        let mut inner = lock(&self.state.inner);
        loop {
            if inner.seq > self.last_seq {
                if let Some(latest) = &inner.latest {
                    self.last_seq = inner.seq;
                    let mut frame = (**latest).clone();
                    let pts = self.config.fps.frame_duration_ns(self.index);
                    self.index = self.index.saturating_add(1);
                    frame.set_pts(pts);
                    return Ok(Some(frame));
                }
            }
            if let Some(error) = &inner.error {
                return Err(SourceError::Io(error.clone()));
            }
            let (guard, timeout) = self
                .state
                .ready
                .wait_timeout(inner, FRAME_WAIT)
                .map_err(|_| SourceError::Io("camera wait was poisoned".to_string()))?;
            inner = guard;
            if timeout.timed_out() && inner.seq == self.last_seq && inner.error.is_none() {
                return Err(SourceError::Io(format!(
                    "camera {} produced no frame",
                    self.config.device.display()
                )));
            }
        }
    }

    fn describe(&self) -> SourceInfo {
        SourceInfo {
            format: PixelFormat::Rgba8,
            width: self.config.width,
            height: self.config.height,
            fps: self.config.fps,
            frame_count: None,
        }
    }

    fn seek_to(&mut self, _pts_ns: i64) -> Result<(), SourceError> {
        Err(SourceError::InvalidConfig(
            "a camera source cannot seek".to_string(),
        ))
    }
}

impl Drop for CameraSubscriber {
    fn drop(&mut self) {
        self.hub.release(&self.key, &self.state);
    }
}

/// Whether a capture failure says another client holds the device.
pub fn camera_error_is_busy(message: &str) -> bool {
    let lower = message.to_ascii_lowercase();
    lower.contains("resource busy")
        || lower.contains("device or resource busy")
        || lower.contains("already in use")
        || lower.contains("ebusy")
}

/// One sentence for a camera failure; a held device is named as busy so the
/// page can show that status instead of the raw ffmpeg text.
pub fn camera_error_message(device: &Path, error: &str) -> String {
    if camera_error_is_busy(error) {
        format!(
            "camera {} is busy (another application is using it)",
            device.display()
        )
    } else {
        format!("camera capture failed: {error}")
    }
}

/// Capture frames until stopped or the capture ends, then remove its slot.
fn run_capture(
    hub: Arc<HubInner>,
    key: String,
    slot: Arc<CameraSlot>,
    config: CameraConfig,
    open: OpenCapture,
    state: Arc<SlotState>,
) {
    let mut source = match open(&config.device, config.width, config.height, config.fps) {
        Ok(source) => source,
        Err(error) => {
            let message = camera_error_message(&config.device, &error.to_string());
            finish_capture(&hub, &key, &slot, &state, Some(message));
            return;
        }
    };
    let outcome = loop {
        if state.stop.load(Ordering::SeqCst) {
            break None;
        }
        match source.next_frame() {
            Ok(Some(frame)) => {
                let arc = Arc::new(frame);
                let mut inner = lock(&state.inner);
                inner.latest = Some(arc);
                inner.seq = inner.seq.saturating_add(1);
                drop(inner);
                state.ready.notify_all();
            }
            Ok(None) => break Some("the camera source ended".to_string()),
            Err(error) => break Some(camera_error_message(&config.device, &error.to_string())),
        }
    };
    drop(source);
    finish_capture(&hub, &key, &slot, &state, outcome);
}

fn finish_capture(
    hub: &HubInner,
    key: &str,
    slot: &Arc<CameraSlot>,
    state: &Arc<SlotState>,
    error: Option<String>,
) {
    let mut slots = lock(&hub.slots);
    {
        let mut inner = lock(&state.inner);
        inner.running = false;
        inner.latest = None;
        if let Some(error) = error {
            inner.error = Some(error);
        }
    }
    if let Some(existing) = slots.get(key) {
        if Arc::ptr_eq(existing, slot) {
            slots.remove(key);
        }
    }
    drop(slots);
    state.ready.notify_all();
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicUsize;
    use std::time::Instant;

    /// A tiny paced camera source the hub can fan out without a device.
    struct TestSource {
        width: u32,
        height: u32,
        fps: FrameRate,
        delay: Duration,
        index: u64,
    }

    impl Source for TestSource {
        fn name(&self) -> &'static str {
            "camera"
        }

        fn next_frame(&mut self) -> Result<Option<Frame>, SourceError> {
            thread::sleep(self.delay);
            let mut frame = Frame::new(self.width, self.height, self.fps.frame_duration_ns(self.index));
            frame.set_pixel(0, 0, [1, 2, 3, 255]);
            self.index += 1;
            Ok(Some(frame))
        }

        fn describe(&self) -> SourceInfo {
            SourceInfo {
                format: PixelFormat::Rgba8,
                width: self.width,
                height: self.height,
                fps: self.fps,
                frame_count: None,
            }
        }
    }

    fn hub_with_counter(opens: Arc<AtomicUsize>, delay: Duration) -> CameraHub {
        CameraHub::with_opener(Arc::new(move |_device, width, height, fps| {
            opens.fetch_add(1, Ordering::SeqCst);
            Ok(Box::new(TestSource {
                width,
                height,
                fps,
                delay,
                index: 0,
            }) as Box<dyn Source>)
        }))
    }

    fn wait_for_empty(hub: &CameraHub) {
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline {
            if hub.active().is_empty() {
                return;
            }
            thread::sleep(Duration::from_millis(5));
        }
        panic!("camera capture did not stop: {:?}", hub.active());
    }

    fn wait_for_opens(opens: &AtomicUsize, want: usize) {
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline {
            if opens.load(Ordering::SeqCst) >= want {
                return;
            }
            thread::sleep(Duration::from_millis(2));
        }
        panic!("capture did not open: got {}", opens.load(Ordering::SeqCst));
    }

    #[test]
    fn one_capture_is_shared_by_two_subscribers() {
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_with_counter(Arc::clone(&opens), Duration::from_millis(2));
        let device = Path::new("/dev/fake0");

        let mut a = hub
            .subscribe(device, 4, 3, FrameRate::hz(100))
            .expect("the first subscriber opens the capture");
        let mut b = hub
            .subscribe(device, 4, 3, FrameRate::hz(100))
            .expect("the second subscriber shares it");
        wait_for_opens(&opens, 1);
        assert_eq!(opens.load(Ordering::SeqCst), 1, "one capture child only");
        let active = hub.active();
        assert_eq!(active.len(), 1);
        assert_eq!(active[0].subscribers, 2);

        let fa = a
            .next_frame()
            .expect("a frame")
            .expect("camera stays open");
        let fb = b
            .next_frame()
            .expect("a frame")
            .expect("camera stays open");
        assert_eq!((fa.width(), fa.height()), (4, 3));
        assert_eq!((fb.width(), fb.height()), (4, 3));
        assert_eq!(fa.pts(), 0);
        assert_eq!(fb.pts(), 0);

        let refused = hub
            .subscribe(device, 8, 8, FrameRate::hz(100))
            .err()
            .expect("a different mode is refused");
        assert!(refused.contains("already open"), "the refusal names the mode: {refused}");

        drop(a);
        assert_eq!(hub.active()[0].subscribers, 1, "one subscriber left");
        drop(b);
        wait_for_empty(&hub);
        assert_eq!(opens.load(Ordering::SeqCst), 1, "no second open");
    }

    #[test]
    fn a_camera_reopens_after_the_last_subscriber_leaves() {
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_with_counter(Arc::clone(&opens), Duration::from_millis(2));
        let device = Path::new("/dev/fake1");

        let mut first = hub
            .subscribe(device, 4, 4, FrameRate::hz(100))
            .expect("first open");
        wait_for_opens(&opens, 1);
        let _ = first.next_frame().expect("frame").expect("open");
        drop(first);
        wait_for_empty(&hub);

        let mut second = hub
            .subscribe(device, 4, 4, FrameRate::hz(100))
            .expect("reopen");
        wait_for_opens(&opens, 2);
        assert_eq!(opens.load(Ordering::SeqCst), 2, "a fresh capture child");
        let frame = second
            .next_frame()
            .expect("frame")
            .expect("open");
        assert_eq!((frame.width(), frame.height()), (4, 4));
        drop(second);
        wait_for_empty(&hub);
    }

    #[test]
    fn a_busy_camera_names_the_device_and_busy() {
        assert!(camera_error_is_busy("ffmpeg: Device or resource busy"));
        assert!(camera_error_is_busy("EBUSY"));
        assert!(!camera_error_is_busy("no such device"));
        let message = camera_error_message(Path::new("/dev/video0"), "Device or resource busy");
        assert!(
            message.contains("/dev/video0") && message.contains("busy"),
            "the busy device is named: {message}"
        );
    }

    #[test]
    fn an_open_failure_reaches_the_subscriber() {
        let hub = CameraHub::with_opener(Arc::new(|_device, _width, _height, _fps| {
            Err(SourceError::Io("no such camera".to_string()))
        }));
        let mut subscriber = hub
            .subscribe(Path::new("/dev/missing"), 4, 4, FrameRate::hz(15))
            .expect("the subscribe starts a capture thread");
        let error = subscriber
            .next_frame()
            .expect_err("the open failure reaches the subscriber");
        assert!(
            error.to_string().contains("no such camera"),
            "the error names the cause: {error}"
        );
        drop(subscriber);
        wait_for_empty(&hub);
    }
}
