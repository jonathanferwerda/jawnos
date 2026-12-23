//! A browser-facing camera stream on the shared camera hub.
//!
//! Studio's camera channels use this when the engine can open the device: one
//! subscriber per watched camera on [`CameraHub`], fanned out as packed JVID
//! frames on a loopback listener (the same framing the preview sink uses). The
//! vision worker subscribes to the same hub entry at the same mode, so the
//! physical capture is still opened once and forked between Studio and gaze /
//! gestures. A machine without the engine keeps the browser `getUserMedia`
//! path.
//!
//! The watch stops when asked, when the capture fails (a held device reports
//! the hub's busy sentence), or when no client attaches or the attached client
//! goes away. Dropping the watch closes the listener and the subscriber.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use crate::camera::CameraHub;
use crate::sink::{PreviewSink, Sink};
use crate::source::{FrameRate, Source};

/// How long a watch waits for its first loopback client before giving up.
const FIRST_CLIENT_WAIT: Duration = Duration::from_secs(15);

/// How long a watch stays alive after its one client disconnects.
const CLIENT_IDLE: Duration = Duration::from_secs(10);

/// One camera stream's capture configuration.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CameraWatchConfig {
    /// The V4L2 device node.
    pub device: PathBuf,
    /// Capture width.
    pub width: u32,
    /// Capture height.
    pub height: u32,
    /// Capture rate.
    pub fps: FrameRate,
}

/// What one camera watch is doing right now.
#[derive(Clone, Debug, PartialEq)]
pub struct CameraWatchStatus {
    /// True while the watch thread is alive.
    pub running: bool,
    /// The device being watched.
    pub device: PathBuf,
    /// Capture width.
    pub width: u32,
    /// Capture height.
    pub height: u32,
    /// Capture rate.
    pub fps: FrameRate,
    /// The loopback port carrying JVID frames.
    pub port: u16,
    /// Frames written to the loopback stream.
    pub frames: u64,
    /// Why the watch stopped, when it stopped on an error.
    pub error: Option<String>,
}

struct WatchInner {
    running: bool,
    frames: u64,
    error: Option<String>,
}

struct WatchState {
    inner: Mutex<WatchInner>,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    match mutex.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// One watched camera on the shared hub.
pub struct CameraWatch {
    config: CameraWatchConfig,
    port: u16,
    state: Arc<WatchState>,
    stop: Arc<AtomicBool>,
}

impl CameraWatch {
    /// Subscribe to `hub` at the config's mode and stream JVID frames on a
    /// free loopback port.
    pub fn start(hub: CameraHub, config: CameraWatchConfig) -> Result<Self, String> {
        let mut source = hub.subscribe(&config.device, config.width, config.height, config.fps)?;
        let mut sink = PreviewSink::bind_loopback().map_err(|error| error.to_string())?;
        let port = sink
            .local_addr()
            .map_err(|error| error.to_string())?
            .port();
        let state = Arc::new(WatchState {
            inner: Mutex::new(WatchInner {
                running: true,
                frames: 0,
                error: None,
            }),
        });
        let stop = Arc::new(AtomicBool::new(false));
        let thread_state = Arc::clone(&state);
        let thread_stop = Arc::clone(&stop);
        let spawned = thread::Builder::new()
            .name("camera-watch".to_string())
            .spawn(move || {
                let outcome = watch_frames(&mut source, &mut sink, &thread_state, &thread_stop);
                let mut inner = lock(&thread_state.inner);
                inner.running = false;
                inner.error = outcome;
            });
        if let Err(error) = spawned {
            return Err(format!("could not start the camera watch: {error}"));
        }
        Ok(Self {
            config,
            port,
            state,
            stop,
        })
    }

    /// The watch's configuration, port and counters.
    pub fn status(&self) -> CameraWatchStatus {
        let inner = lock(&self.state.inner);
        CameraWatchStatus {
            running: inner.running,
            device: self.config.device.clone(),
            width: self.config.width,
            height: self.config.height,
            fps: self.config.fps,
            port: self.port,
            frames: inner.frames,
            error: inner.error.clone(),
        }
    }

    /// Ask the watch to stop; the source is released on its next frame.
    pub fn stop(&self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

impl Drop for CameraWatch {
    fn drop(&mut self) {
        self.stop();
    }
}

fn watch_frames(
    source: &mut crate::camera::CameraSubscriber,
    sink: &mut PreviewSink,
    state: &Arc<WatchState>,
    stop: &Arc<AtomicBool>,
) -> Option<String> {
    let started = Instant::now();
    let mut saw_client = false;
    let mut lost_at: Option<Instant> = None;
    loop {
        if stop.load(Ordering::SeqCst) {
            return None;
        }
        match source.next_frame() {
            Ok(Some(frame)) => {
                if let Err(error) = sink.write(&frame) {
                    return Some(error.to_string());
                }
                {
                    let mut inner = lock(&state.inner);
                    inner.frames = inner.frames.saturating_add(1);
                }
                if sink.has_client() {
                    saw_client = true;
                    lost_at = None;
                } else if saw_client {
                    let at = *lost_at.get_or_insert_with(Instant::now);
                    if at.elapsed() >= CLIENT_IDLE {
                        return None;
                    }
                } else if started.elapsed() >= FIRST_CLIENT_WAIT {
                    return None;
                }
            }
            Ok(None) => return Some("the camera source ended".to_string()),
            Err(error) => return Some(error.to_string()),
        }
    }
}

/// Adopt the mode of an active capture on `device`, so a second subscriber
/// (Studio and vision) shares the one physical capture instead of hitting the
/// hub's mode refusal.
pub fn active_camera_mode(hub: &CameraHub, device: &Path) -> Option<(u32, u32, FrameRate)> {
    hub.active()
        .into_iter()
        .find(|capture| capture.device == device)
        .map(|capture| (capture.width, capture.height, capture.fps))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::source::{Source, SourceError, SourceInfo};
    use crate::{Frame, PixelFormat};
    use std::io::Read;
    use std::net::TcpStream;
    use std::sync::atomic::AtomicUsize;

    struct PacedSource {
        width: u32,
        height: u32,
        fps: FrameRate,
        index: u64,
        fail: Option<String>,
    }

    impl Source for PacedSource {
        fn name(&self) -> &'static str {
            "camera"
        }

        fn next_frame(&mut self) -> Result<Option<Frame>, SourceError> {
            if let Some(message) = &self.fail {
                return Err(SourceError::Io(message.clone()));
            }
            thread::sleep(Duration::from_millis(2));
            let mut frame = Frame::new(self.width, self.height, self.fps.frame_duration_ns(self.index));
            frame.set_pixel(0, 0, [10, 20, 30, 255]);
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

    fn hub_for(fail: Option<String>, opens: Arc<AtomicUsize>) -> CameraHub {
        CameraHub::with_opener(Arc::new(move |_device, width, height, fps| {
            opens.fetch_add(1, Ordering::SeqCst);
            Ok(Box::new(PacedSource {
                width,
                height,
                fps,
                index: 0,
                fail: fail.clone(),
            }) as Box<dyn Source>)
        }))
    }

    fn config() -> CameraWatchConfig {
        CameraWatchConfig {
            device: PathBuf::from("/dev/fake-watch0"),
            width: 4,
            height: 3,
            fps: FrameRate::hz(100),
        }
    }

    fn wait_status<F: Fn(&CameraWatchStatus) -> bool>(watch: &CameraWatch, want: F) -> CameraWatchStatus {
        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            let status = watch.status();
            if want(&status) {
                return status;
            }
            thread::sleep(Duration::from_millis(2));
        }
        panic!("watch status never matched: {:?}", watch.status());
    }

    #[test]
    fn a_watch_streams_jvid_frames_to_its_client() {
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_for(None, Arc::clone(&opens));
        let watch = CameraWatch::start(hub.clone(), config()).expect("watch starts");
        let status = watch.status();
        assert!(status.running);
        assert!(status.port > 0);
        let mut client = TcpStream::connect(("127.0.0.1", status.port)).expect("connect");
        client
            .set_read_timeout(Some(Duration::from_secs(2)))
            .expect("timeout");
        let mut header = [0u8; crate::PREVIEW_HEADER_LEN];
        client.read_exact(&mut header).expect("a frame header");
        let parsed = crate::PreviewHeader::from_bytes(&header).expect("a JVID header");
        assert_eq!((parsed.width, parsed.height), (4, 3));
        let mut pixels = vec![0u8; parsed.frame_len().expect("frame length")];
        client.read_exact(&mut pixels).expect("frame pixels");
        assert_eq!(&pixels[0..4], &[10, 20, 30, 255]);
        assert_eq!(opens.load(Ordering::SeqCst), 1, "one capture opened");
        assert_eq!(hub.active()[0].subscribers, 1);
        let after = wait_status(&watch, |st| st.frames >= 1);
        assert!(after.frames >= 1, "the watch counted its frame");
        watch.stop();
        let stopped = wait_status(&watch, |st| !st.running);
        assert!(stopped.error.is_none(), "a requested stop is not an error: {:?}", stopped.error);
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline && !hub.active().is_empty() {
            thread::sleep(Duration::from_millis(2));
        }
        assert!(hub.active().is_empty(), "the capture stops with the watch");
    }

    #[test]
    fn a_busy_camera_reports_the_busy_sentence() {
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_for(Some("Device or resource busy".to_string()), opens);
        let watch = CameraWatch::start(hub, config()).expect("watch starts");
        let stopped = wait_status(&watch, |st| !st.running);
        let error = stopped.error.unwrap_or_default();
        assert!(
            error.contains("/dev/fake-watch0") && error.contains("busy"),
            "the busy device is named: {error}"
        );
    }

    #[test]
    fn a_second_subscriber_shares_the_same_capture() {
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_for(None, Arc::clone(&opens));
        let watch = CameraWatch::start(hub.clone(), config()).expect("watch starts");
        let _second = hub
            .subscribe(&config().device, 4, 3, FrameRate::hz(100))
            .expect("a second subscriber shares the capture");
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline && opens.load(Ordering::SeqCst) == 0 {
            thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(opens.load(Ordering::SeqCst), 1, "still one capture");
        assert_eq!(hub.active()[0].subscribers, 2);
        assert_eq!(
            active_camera_mode(&hub, Path::new("/dev/fake-watch0")),
            Some((4, 3, FrameRate::hz(100)))
        );
        watch.stop();
    }
}
