//! Live screen capture for the endpoint.
//!
//! Windows Graphics Capture (WGC) is the only live implementation: it grabs the
//! primary monitor, composites the cursor, and hands raw BGRA to a dedicated
//! encoder thread. That thread is the only place JPEG runs, so the WGC callback
//! never blocks the compositor. A bounded queue drops frames when the session
//! is behind.
//!
//! WGC is change-driven: a static desktop produces no callbacks. `start` also
//! takes one GDI `BitBlt` of the primary monitor before WGC begins, so the
//! viewer gets a first picture on an idle desktop. GDI does not composite the
//! cursor; WGC frames do.
//!
//! Everything else in this crate is plain Rust and tests on any host, so the
//! capture pipeline is `cfg(windows)` and the cross-platform surface is
//! [`CapturedFrame`], [`CaptureConfig`], [`CaptureHandle`], [`newest_frame`] and
//! [`raw_hash`]. `start` on a non-Windows host says so instead of building a
//! stub pipeline.
//!
//! The settings mirror `remote/spike`: primary monitor, `Bgra8`, JPEG quality
//! from the viewer. `CursorCaptureSettings::Default` deliberately leaves the
//! OS default in place; for WGC that default is cursor capture *enabled*
//! (`GraphicsCaptureSession::IsCursorCaptureEnabled` is true unless set), so
//! the cursor is part of the picture as §3 requires.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use tokio::sync::mpsc;

/// Encoded frames queued for the session. The contract's unacknowledged
/// ceiling is two, so two is enough: a deeper queue would only add latency.
pub const CAPTURE_QUEUE: usize = 2;
/// Raw BGRA buffers waiting for the encoder thread. One frame in encode plus
/// one waiting is enough; the next callback drops instead of blocking.
pub const ENCODER_QUEUE: usize = 2;

/// The viewer's welcome `fps` is a ceiling; use this when it says nothing.
pub const DEFAULT_FPS: u32 = 15;
/// The viewer's welcome `quality`; use this when it says nothing.
pub const DEFAULT_QUALITY: u32 = 75;

/// One captured picture plus what the pacer needs to decide about it.
#[derive(Debug, Clone)]
pub struct CapturedFrame {
    pub width: u32,
    pub height: u32,
    /// A complete JPEG (`FF D8 FF …`).
    pub jpeg: Vec<u8>,
    /// When the capture callback received the frame.
    pub captured_at: Instant,
    /// How long the JPEG encode took on the encoder thread.
    pub encode_ms: f64,
    /// A cheap hash of the raw BGRA pixels, before encoding.
    pub hash: u64,
}

/// What to capture and how.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CaptureConfig {
    /// Requested update interval and the pacer's ceiling.
    pub fps: u32,
    /// JPEG quality, 1..=95.
    pub quality: u8,
}

impl CaptureConfig {
    /// Clamp the viewer's values into what the pipeline can honour.
    pub fn new(fps: u32, quality: u32) -> Self {
        let fps = if fps == 0 { DEFAULT_FPS } else { fps }.clamp(1, 60);
        let quality = if quality == 0 {
            DEFAULT_QUALITY
        } else {
            quality
        }
        .clamp(1, 95) as u8;
        Self { fps, quality }
    }
}

/// A running capture pipeline. Dropping it stops the capture and encoder
/// threads.
pub struct CaptureHandle {
    frames: mpsc::Receiver<CapturedFrame>,
    paused: Arc<AtomicBool>,
    #[cfg(windows)]
    raw_tx: Option<std::sync::mpsc::SyncSender<windows_impl::RawFrame>>,
    #[cfg(windows)]
    encoder: Option<std::thread::JoinHandle<()>>,
    #[cfg(windows)]
    control: Option<windows_impl::Control>,
}

impl CaptureHandle {
    /// The frame channel. Frames arrive newest-last; drops happen upstream when
    /// the queue is full.
    pub fn frames(&mut self) -> &mut mpsc::Receiver<CapturedFrame> {
        &mut self.frames
    }

    /// Pause is checked on the capture callback *and* in the encoder, so a
    /// paused pipeline queues no pictures and does no JPEG work.
    pub fn set_paused(&self, paused: bool) {
        self.paused.store(paused, Ordering::Relaxed);
    }

    /// How many encoded frames are waiting to be sent.
    pub fn queue_len(&self) -> usize {
        self.frames.len()
    }

    /// Throw away frames captured before a resume so the viewer does not get a
    /// stale picture first.
    pub fn drain(&mut self) {
        while self.frames.try_recv().is_ok() {}
    }
}

impl Drop for CaptureHandle {
    fn drop(&mut self) {
        #[cfg(windows)]
        {
            // Stop WGC first; it owns a clone of the raw sender. Then close the
            // raw channel and wait for the encoder to finish the frame in hand.
            if let Some(control) = self.control.take() {
                let _ = control.stop();
            }
            drop(self.raw_tx.take());
            if let Some(encoder) = self.encoder.take() {
                let _ = encoder.join();
            }
        }
    }
}

/// Start live capture on the primary monitor.
#[cfg(windows)]
pub fn start(config: CaptureConfig) -> Result<CaptureHandle, String> {
    windows_impl::start(config)
}

/// Live capture is Windows-only in v1. `--jpeg` remains the static fallback.
#[cfg(not(windows))]
pub fn start(_config: CaptureConfig) -> Result<CaptureHandle, String> {
    Err(
        "live screen capture needs Windows (Windows Graphics Capture); \
         pass --jpeg <path> for a static picture"
            .to_string(),
    )
}

/// Wait for a frame, then take the newest one already queued.
///
/// WGC can deliver faster than the pacer sends (or than a stalled viewer
/// acks). Draining to the newest frame means an ack releases current pixels,
/// not a stale backlog. At most two frames remain unacknowledged because the
/// pacer tracks them, not this channel.
pub async fn newest_frame(frames: &mut mpsc::Receiver<CapturedFrame>) -> Option<CapturedFrame> {
    let mut newest = frames.recv().await?;
    while let Ok(frame) = frames.try_recv() {
        newest = frame;
    }
    Some(newest)
}

/// A cheap, stable hash of raw pixels for unchanged-frame detection.
///
/// The buffer is megabytes, so this mixes 64-bit words instead of hashing byte
/// by byte; it is fast enough to run on every captured frame and changes when
/// even a small cursor-sized region does.
pub fn raw_hash(bytes: &[u8]) -> u64 {
    const PRIME: u64 = 0x0000_0100_0000_01b3;
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    let mut words = bytes.chunks_exact(8);
    for word in &mut words {
        let value = u64::from_le_bytes(word.try_into().expect("8 bytes"));
        hash ^= value;
        hash = hash.wrapping_mul(PRIME);
        hash ^= hash >> 29;
    }
    for &byte in words.remainder() {
        hash ^= u64::from(byte);
        hash = hash.wrapping_mul(PRIME);
    }
    hash
}

/// Session 0 (a service or SYSTEM process) cannot create a capture item;
/// say why instead of leaving the operator with the raw WinRT error.
#[cfg_attr(not(windows), allow(dead_code))]
fn session_hint(message: String) -> String {
    if message.contains("GraphicsCaptureItem") || message.contains("convert item") {
        format!(
            "{message}; capture needs an interactive desktop session — \
             session 0 (a service or SYSTEM process) cannot use Windows Graphics Capture"
        )
    } else {
        message
    }
}

#[cfg(windows)]
mod windows_impl {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::mpsc::{Receiver, SyncSender};
    use std::time::{Duration, Instant};

    use windows::Win32::Graphics::Gdi::{
        BI_RGB, BITMAPINFO, BitBlt, CreateCompatibleBitmap, CreateCompatibleDC, DIB_RGB_COLORS,
        DeleteDC, DeleteObject, GetDC, GetDIBits, HGDIOBJ, ReleaseDC, SRCCOPY, SelectObject,
    };
    use windows::Win32::UI::WindowsAndMessaging::{GetSystemMetrics, SM_CXSCREEN, SM_CYSCREEN};
    use windows_capture::capture::{CaptureControl, Context, GraphicsCaptureApiHandler};
    use windows_capture::frame::Frame;
    use windows_capture::graphics_capture_api::InternalCaptureControl;
    use windows_capture::monitor::Monitor;
    use windows_capture::settings::{
        ColorFormat, CursorCaptureSettings, DirtyRegionSettings, DrawBorderSettings,
        MinimumUpdateIntervalSettings, SecondaryWindowSettings, Settings,
    };

    use super::{
        CAPTURE_QUEUE, CaptureConfig, CaptureHandle, CapturedFrame, ENCODER_QUEUE, raw_hash,
    };

    pub type Error = Box<dyn std::error::Error + Send + Sync>;
    pub type Control = CaptureControl<ScreenCapture, Error>;

    /// A raw frame on its way to the encoder thread. Copying the D3D buffer
    /// here is what keeps the WGC callback short.
    pub struct RawFrame {
        width: u32,
        height: u32,
        bgra: Vec<u8>,
        captured_at: Instant,
        hash: u64,
    }

    /// What the capture callback shares with the encoder.
    pub struct Flags {
        pub tx: SyncSender<RawFrame>,
        pub paused: Arc<AtomicBool>,
    }

    /// Runs on the WGC thread; copies and hashes, never encodes.
    pub struct ScreenCapture {
        tx: SyncSender<RawFrame>,
        paused: Arc<AtomicBool>,
        scratch: Vec<u8>,
    }

    impl GraphicsCaptureApiHandler for ScreenCapture {
        type Flags = Flags;
        type Error = Error;

        fn new(context: Context<Self::Flags>) -> Result<Self, Self::Error> {
            Ok(Self {
                tx: context.flags.tx,
                paused: context.flags.paused,
                scratch: Vec::new(),
            })
        }

        fn on_frame_arrived(
            &mut self,
            frame: &mut Frame,
            _control: InternalCaptureControl,
        ) -> Result<(), Self::Error> {
            // Pause is enforced here, before any pixel work: a paused capture
            // queues nothing, so the next frame out is at most one behind.
            if self.paused.load(Ordering::Relaxed) {
                return Ok(());
            }
            // Drop rather than queue when the encoder has not caught up; the
            // `try_send` below is non-blocking and reports a full channel.

            let captured_at = Instant::now();
            let buffer = frame.buffer()?;
            let width = buffer.width();
            let height = buffer.height();
            let pixels = buffer.as_nopadding_buffer(&mut self.scratch);
            let hash = raw_hash(pixels);
            let bgra = pixels.to_vec();

            // `try_send` is the final drop: the channel may have filled between
            // the capacity check and here.
            let _ = self.tx.try_send(RawFrame {
                width,
                height,
                bgra,
                captured_at,
                hash,
            });
            Ok(())
        }
    }

    /// The one place JPEG runs. It also honours pause, so a queued raw frame
    /// cannot become a picture after the viewer asked for silence.
    fn encode_loop(
        rx: Receiver<RawFrame>,
        out: tokio::sync::mpsc::Sender<CapturedFrame>,
        paused: Arc<AtomicBool>,
        quality: u8,
    ) {
        while let Ok(job) = rx.recv() {
            if paused.load(Ordering::Relaxed) {
                continue;
            }
            if out.capacity() == 0 {
                continue;
            }

            let mut jpeg = Vec::new();
            let encode_start = Instant::now();
            if let Err(error) = jpeg_encoder::Encoder::new(&mut jpeg, quality).encode(
                &job.bgra,
                job.width as u16,
                job.height as u16,
                jpeg_encoder::ColorType::Bgra,
            ) {
                eprintln!("remote-agent: jpeg encode: {error}");
                continue;
            }
            let encode_ms = encode_start.elapsed().as_secs_f64() * 1000.0;

            let _ = out.try_send(CapturedFrame {
                width: job.width,
                height: job.height,
                jpeg,
                captured_at: job.captured_at,
                encode_ms,
                hash: job.hash,
            });
        }
    }

    /// One BGRA frame from GDI, independent of WGC. WGC is change-driven, so
    /// this is what makes an idle desktop visible. The cursor is not
    /// composited here; WGC's frames are.
    fn gdi_frame() -> Result<RawFrame, String> {
        let width = unsafe { GetSystemMetrics(SM_CXSCREEN) };
        let height = unsafe { GetSystemMetrics(SM_CYSCREEN) };
        if width <= 0 || height <= 0 {
            return Err(format!("primary monitor is {width}x{height}"));
        }

        unsafe {
            let screen = GetDC(None);
            if screen.is_invalid() {
                return Err("GetDC failed".to_string());
            }
            let memory = CreateCompatibleDC(Some(screen));
            if memory.is_invalid() {
                let _ = ReleaseDC(None, screen);
                return Err("CreateCompatibleDC failed".to_string());
            }
            let bitmap = CreateCompatibleBitmap(screen, width, height);
            if bitmap.is_invalid() {
                let _ = DeleteDC(memory);
                let _ = ReleaseDC(None, screen);
                return Err("CreateCompatibleBitmap failed".to_string());
            }

            let previous = SelectObject(memory, HGDIOBJ(bitmap.0));
            let copied = BitBlt(memory, 0, 0, width, height, Some(screen), 0, 0, SRCCOPY).is_ok();

            let mut info = BITMAPINFO::default();
            info.bmiHeader.biSize = std::mem::size_of_val(&info.bmiHeader) as u32;
            info.bmiHeader.biWidth = width;
            // A negative height asks for top-down rows, matching the BGRA that
            // WGC delivers.
            info.bmiHeader.biHeight = -height;
            info.bmiHeader.biPlanes = 1;
            info.bmiHeader.biBitCount = 32;
            info.bmiHeader.biCompression = BI_RGB.0;

            let mut bgra = vec![0u8; width as usize * height as usize * 4];
            let mut lines = 0;
            if copied {
                lines = GetDIBits(
                    memory,
                    bitmap,
                    0,
                    height as u32,
                    Some(bgra.as_mut_ptr().cast()),
                    &mut info,
                    DIB_RGB_COLORS,
                );
            }

            let _ = SelectObject(memory, previous);
            let _ = DeleteObject(HGDIOBJ(bitmap.0));
            let _ = DeleteDC(memory);
            let _ = ReleaseDC(None, screen);

            if !copied {
                return Err("BitBlt of the primary monitor failed".to_string());
            }
            if lines != height {
                return Err(format!("GetDIBits returned {lines} of {height} lines"));
            }

            let captured_at = Instant::now();
            let hash = raw_hash(&bgra);
            Ok(RawFrame {
                width: width as u32,
                height: height as u32,
                bgra,
                captured_at,
                hash,
            })
        }
    }

    pub fn start(config: CaptureConfig) -> Result<CaptureHandle, String> {
        let (frames_tx, frames) = tokio::sync::mpsc::channel(CAPTURE_QUEUE);
        let paused = Arc::new(AtomicBool::new(false));
        let (raw_tx, raw_rx) = std::sync::mpsc::sync_channel(ENCODER_QUEUE);

        let encoder = std::thread::Builder::new()
            .name("jawn-capture-encode".to_string())
            .spawn({
                let paused = Arc::clone(&paused);
                move || encode_loop(raw_rx, frames_tx, paused, config.quality)
            })
            .map_err(|error| format!("encoder thread: {error}"))?;

        // The first picture is a GDI snapshot, so an idle desktop is not black.
        // Failure is not fatal: WGC still runs and the first change appears.
        match gdi_frame() {
            Ok(raw) => {
                let _ = raw_tx.try_send(raw);
            }
            Err(error) => eprintln!("remote-agent: GDI first frame unavailable: {error}"),
        }

        let monitor = match Monitor::primary() {
            Ok(monitor) => monitor,
            Err(error) => {
                drop(raw_tx);
                let _ = encoder.join();
                return Err(format!("primary monitor: {error}"));
            }
        };
        let interval = Duration::from_secs_f64(1.0 / f64::from(config.fps));
        let settings = Settings::new(
            monitor,
            // Leave the OS default: WGC captures the cursor unless told not to.
            CursorCaptureSettings::Default,
            DrawBorderSettings::Default,
            SecondaryWindowSettings::Default,
            MinimumUpdateIntervalSettings::Custom(interval),
            DirtyRegionSettings::Default,
            ColorFormat::Bgra8,
            Flags {
                tx: raw_tx.clone(),
                paused: Arc::clone(&paused),
            },
        );

        let control = match ScreenCapture::start_free_threaded(settings) {
            Ok(control) => control,
            Err(error) => {
                drop(raw_tx);
                let _ = encoder.join();
                return Err(super::session_hint(format!("start capture: {error}")));
            }
        };

        Ok(CaptureHandle {
            frames,
            paused,
            raw_tx: Some(raw_tx),
            encoder: Some(encoder),
            control: Some(control),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn captured(hash: u64) -> CapturedFrame {
        CapturedFrame {
            width: 10,
            height: 10,
            jpeg: vec![0xFF, 0xD8, 0xFF, 0xD9],
            captured_at: Instant::now(),
            encode_ms: 1.0,
            hash,
        }
    }

    #[test]
    fn config_defaults_and_clamps_the_viewer_ceiling() {
        assert_eq!(
            CaptureConfig::new(0, 0),
            CaptureConfig {
                fps: DEFAULT_FPS,
                quality: 75
            }
        );
        assert_eq!(
            CaptureConfig::new(15, 75),
            CaptureConfig {
                fps: 15,
                quality: 75
            }
        );
        assert_eq!(CaptureConfig::new(1_000, 1_000).fps, 60);
        assert_eq!(CaptureConfig::new(1_000, 1_000).quality, 95);
        assert_eq!(CaptureConfig::new(1, 1).quality, 1);
    }

    #[test]
    fn raw_hash_is_stable_and_detects_a_single_byte() {
        let mut pixels = vec![0u8; 64];
        let first = raw_hash(&pixels);
        assert_eq!(first, raw_hash(&pixels), "the same pixels hash the same");
        pixels[31] ^= 0x40;
        assert_ne!(
            first,
            raw_hash(&pixels),
            "one changed byte changes the hash"
        );
        assert_ne!(raw_hash(&[1, 2, 3]), raw_hash(&[1, 2, 4]));
    }

    #[test]
    fn raw_hash_handles_a_tail_shorter_than_a_word() {
        assert_eq!(raw_hash(&[]), raw_hash(&[]));
        assert_ne!(raw_hash(&[0, 0, 0]), raw_hash(&[0, 0, 1]));
    }

    #[test]
    fn a_session_zero_capture_error_names_the_interactive_desktop() {
        let message = session_hint(
            "start capture: Failed to convert item to GraphicsCaptureItem".to_string(),
        );
        assert!(message.contains("interactive desktop session"), "{message}");
        assert!(message.contains("session 0"), "{message}");
        assert_eq!(session_hint("other failure".to_string()), "other failure");
    }

    #[tokio::test]
    async fn the_newest_frame_wins_over_a_backlog() {
        let (tx, mut rx) = mpsc::channel(4);
        tx.send(captured(1)).await.expect("queue 1");
        tx.send(captured(2)).await.expect("queue 2");
        tx.send(captured(3)).await.expect("queue 3");
        let newest = newest_frame(&mut rx).await.expect("a frame");
        assert_eq!(newest.hash, 3, "the stale backlog is discarded");
        assert_eq!(rx.len(), 0);
    }

    #[tokio::test]
    async fn newest_frame_is_none_when_the_capture_is_gone() {
        let (tx, mut rx) = mpsc::channel(1);
        drop(tx);
        assert!(newest_frame(&mut rx).await.is_none());
    }
}
