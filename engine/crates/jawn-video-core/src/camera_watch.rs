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
use crate::sink::{BroadcastFormat, BroadcastProfile, BroadcastSink, PreviewSink, Sink, SinkError};
use crate::source::{FrameRate, Source};
use crate::Frame;

/// How long a watch waits for its first loopback client before giving up.
const FIRST_CLIENT_WAIT: Duration = Duration::from_secs(15);

/// How long a watch stays alive after its one client disconnects.
const CLIENT_IDLE: Duration = Duration::from_secs(10);

/// The wire framing a camera watch sends to its loopback client.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum CameraWatchFormat {
    /// Raw RGBA behind a 32-byte JVID header (lowest latency on loopback).
    #[default]
    Jvid,
    /// A 16-byte MVID header and one JPEG per frame, for a share over a link.
    Mjpeg,
}

impl CameraWatchFormat {
    /// The wire name, for a command, status line or saved plan.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Jvid => "jvid",
            Self::Mjpeg => "mjpeg",
        }
    }

    /// Parse the wire name. Only `"jvid"` and `"mjpeg"` are accepted.
    pub fn from_wire(name: &str) -> Option<Self> {
        match name {
            "jvid" => Some(Self::Jvid),
            "mjpeg" => Some(Self::Mjpeg),
            _ => None,
        }
    }
}

/// The camera watch's MJPEG quality: ffmpeg's `-q:v` (lower is better) and a
/// height cap. The same `medium` shape the broadcast ladder uses: good enough
/// for a camera share while keeping a 640x480 frame to a few tens of KB.
const WATCH_MJPEG_PROFILE: BroadcastProfile = BroadcastProfile { q: 10, height: 720 };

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
    /// The framing its loopback client receives.
    pub format: CameraWatchFormat,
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
    /// The loopback port carrying frames.
    pub port: u16,
    /// The wire framing the loopback stream carries.
    pub format: CameraWatchFormat,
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

/// One watched camera's loopback sink: raw JVID, or an MJPEG broadcast sink
/// whose encoder is spawned only while a client is attached.
enum WatchSink {
    Jvid(PreviewSink),
    Mjpeg(BroadcastSink),
}

impl WatchSink {
    fn bind(format: CameraWatchFormat) -> Result<Self, String> {
        match format {
            CameraWatchFormat::Jvid => PreviewSink::bind_loopback()
                .map(Self::Jvid)
                .map_err(|error| error.to_string()),
            CameraWatchFormat::Mjpeg => BroadcastSink::bind_with_profile(
                0,
                BroadcastFormat::Mjpeg,
                WATCH_MJPEG_PROFILE,
            )
            .map(Self::Mjpeg)
            .map_err(|error| error.to_string()),
        }
    }

    fn local_addr(&self) -> Result<std::net::SocketAddr, String> {
        match self {
            Self::Jvid(sink) => sink.local_addr().map_err(|error| error.to_string()),
            Self::Mjpeg(sink) => sink.local_addr().map_err(|error| error.to_string()),
        }
    }

    fn has_client(&self) -> bool {
        match self {
            Self::Jvid(sink) => sink.has_client(),
            Self::Mjpeg(sink) => sink.has_clients(),
        }
    }

    fn write(&mut self, frame: &Frame) -> Result<(), SinkError> {
        match self {
            Self::Jvid(sink) => sink.write(frame),
            Self::Mjpeg(sink) => sink.write(frame),
        }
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
    /// Subscribe to `hub` at the config's mode and stream its frames on a
    /// free loopback port in the configured framing.
    pub fn start(hub: CameraHub, config: CameraWatchConfig) -> Result<Self, String> {
        let mut source = hub.subscribe(&config.device, config.width, config.height, config.fps)?;
        let mut sink = WatchSink::bind(config.format)?;
        let port = sink.local_addr()?.port();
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
            format: self.config.format,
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
    sink: &mut WatchSink,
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
            format: CameraWatchFormat::Jvid,
        }
    }

    fn mjpeg_config() -> CameraWatchConfig {
        CameraWatchConfig {
            device: PathBuf::from("/dev/fake-watch0"),
            width: 16,
            height: 16,
            fps: FrameRate::hz(100),
            format: CameraWatchFormat::Mjpeg,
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
    fn the_watch_format_parses_and_is_reported() {
        assert_eq!(CameraWatchFormat::from_wire("jvid"), Some(CameraWatchFormat::Jvid));
        assert_eq!(CameraWatchFormat::from_wire("mjpeg"), Some(CameraWatchFormat::Mjpeg));
        assert_eq!(CameraWatchFormat::from_wire("mpeg"), None);
        assert_eq!(CameraWatchFormat::default(), CameraWatchFormat::Jvid);
        assert_eq!(CameraWatchFormat::Jvid.as_str(), "jvid");
        assert_eq!(CameraWatchFormat::Mjpeg.as_str(), "mjpeg");
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_for(None, opens);
        let watch = CameraWatch::start(hub, mjpeg_config()).expect("an MJPEG watch starts");
        assert_eq!(watch.status().format, CameraWatchFormat::Mjpeg);
        watch.stop();
    }

    #[test]
    fn an_mjpeg_watch_streams_divm_framed_jpegs_to_its_client() {
        let opens = Arc::new(AtomicUsize::new(0));
        let hub = hub_for(None, opens);
        let watch = CameraWatch::start(hub, mjpeg_config()).expect("an MJPEG watch starts");
        let status = watch.status();
        let mut client = TcpStream::connect(("127.0.0.1", status.port)).expect("connect");
        client
            .set_read_timeout(Some(Duration::from_millis(250)))
            .expect("timeout");
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut received: Vec<u8> = Vec::new();
        let mut framed = false;
        while Instant::now() < deadline && !framed {
            let watched = watch.status();
            if !watched.running {
                let error = watched.error.unwrap_or_default();
                if error.contains("ffmpeg") {
                    eprintln!("skipping the MJPEG camera watch test: {error}");
                    watch.stop();
                    return;
                }
                panic!("the MJPEG watch stopped early: {error}");
            }
            let mut chunk = [0u8; 64 * 1024];
            match client.read(&mut chunk) {
                Ok(0) => panic!("the watch client closed"),
                Ok(read) => received.extend_from_slice(&chunk[..read]),
                Err(error)
                    if error.kind() == std::io::ErrorKind::WouldBlock
                        || error.kind() == std::io::ErrorKind::TimedOut => {}
                Err(error) => panic!("read an MJPEG frame: {error}"),
            }
            framed = received.len() >= 18
                && &received[0..4] == b"DIVM"
                && &received[16..18] == &[0xFF, 0xD8]
                && received
                    .windows(2)
                    .enumerate()
                    .skip(16)
                    .any(|(_, pair)| pair == [0xFF, 0xD9]);
        }
        assert!(framed, "an MVID JPEG frame arrived within five seconds");
        watch.stop();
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
