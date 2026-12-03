//! Webcam capture for the endpoint.
//!
//! The agent shows its own camera to the room while a remote session runs, so
//! the person at the House can see who is at the machine. Frames leave as
//! complete JPEGs; the session layer wraps each one in a binary camera message.
//!
//! Windows Media Foundation is the only live implementation. `start` opens the
//! first video capture device, prefers the camera's native MJPG so no decode is
//! needed, and falls back to RGB32 with `jpeg_encoder::Encoder` on the capture
//! thread. Frames are produced on a dedicated thread because both COM and the
//! source reader are apartment-bound; the async side only receives from a
//! bounded channel and drops frames when the session falls behind.
//!
//! The rest of this crate tests on any host, so the capture itself is
//! `cfg(windows)` and only [`CameraFrame`], [`available`] and [`CameraHandle`]
//! are cross-platform. On a non-Windows host `available` says false and `start`
//! explains why instead of building a stub pipeline.

use std::time::Instant;

use tokio::sync::mpsc;

/// Frames the session may hold before a new capture is dropped. Two is enough
/// for the newest picture plus one in flight; a deeper queue only adds latency.
#[cfg_attr(not(windows), allow(dead_code))]
pub const CAMERA_QUEUE: usize = 2;

/// The default ceiling when the viewer's welcome says nothing.
#[cfg_attr(not(windows), allow(dead_code))]
pub const DEFAULT_FPS: u32 = 15;
/// The default JPEG quality when the viewer's welcome says nothing.
#[cfg_attr(not(windows), allow(dead_code))]
pub const DEFAULT_QUALITY: u8 = 75;

/// One camera picture plus the dimensions the viewer needs to lay it out.
#[derive(Debug, Clone)]
pub struct CameraFrame {
    /// A complete JPEG (`FF D8 FF …`).
    pub jpeg: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub captured_at: Instant,
}

/// A running camera. Dropping it stops capture and joins the capture thread.
pub struct CameraHandle {
    frames: mpsc::Receiver<CameraFrame>,
    #[cfg(windows)]
    running: std::sync::Arc<std::sync::atomic::AtomicBool>,
    #[cfg(windows)]
    thread: Option<std::thread::JoinHandle<()>>,
}

impl CameraHandle {
    /// Start the default video capture device at up to `fps` (clamped to
    /// 1..=15) with JPEG quality clamped to 1..=95.
    #[cfg(windows)]
    pub fn start(fps: u32, quality: u8) -> Result<Self, String> {
        windows_impl::start(fps, quality)
    }

    /// Camera capture is Windows-only in v1.
    #[cfg(not(windows))]
    pub fn start(_fps: u32, _quality: u8) -> Result<Self, String> {
        Err("camera capture needs Windows".to_string())
    }

    /// The frame channel. Frames arrive newest-last; drops happen on the capture
    /// thread when the channel is full.
    pub fn frames(&mut self) -> &mut mpsc::Receiver<CameraFrame> {
        &mut self.frames
    }

    /// Stop capture and wait for the capture thread. Idempotent with `Drop`.
    pub fn stop(mut self) {
        self.shutdown();
    }

    #[cfg(windows)]
    fn shutdown(&mut self) {
        self.running
            .store(false, std::sync::atomic::Ordering::Relaxed);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }

    #[cfg(not(windows))]
    fn shutdown(&mut self) {}
}

impl Drop for CameraHandle {
    fn drop(&mut self) {
        self.shutdown();
    }
}

/// True when a camera is present and can be opened.
///
/// This really opens the device, so it is not free and it can say false while
/// another process already holds an exclusive camera.
#[cfg(windows)]
pub fn available() -> bool {
    windows_impl::available()
}

/// Camera capture is Windows-only in v1.
#[cfg(not(windows))]
pub fn available() -> bool {
    false
}

/// The viewer's `fps` is a ceiling; the wire contract tops out at 15.
#[cfg_attr(not(windows), allow(dead_code))]
fn clamp_fps(fps: u32) -> u32 {
    fps.clamp(1, 15)
}

/// JPEG quality stays in the range the contract advertises.
#[cfg_attr(not(windows), allow(dead_code))]
fn clamp_quality(quality: u8) -> u8 {
    quality.clamp(1, 95)
}

/// Media Foundation hands back a complete JPEG for MJPG. Check the SOI and the
/// first marker byte rather than trusting the negotiated subtype alone.
#[cfg_attr(not(windows), allow(dead_code))]
fn looks_like_jpeg(bytes: &[u8]) -> bool {
    bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF
}

#[cfg(windows)]
mod windows_impl {
    use std::ffi::c_void;
    use std::ptr;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::time::{Duration, Instant};

    use tokio::sync::mpsc;

    use windows::Win32::Foundation::RPC_E_CHANGED_MODE;
    use windows::Win32::Media::MediaFoundation::{
        IMFActivate, IMFAttributes, IMFMediaSource, IMFSample, IMFSourceReader,
        MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID,
        MF_MT_DEFAULT_STRIDE, MF_MT_FRAME_SIZE, MF_MT_MAJOR_TYPE, MF_MT_SUBTYPE,
        MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, MF_SOURCE_READER_FIRST_VIDEO_STREAM,
        MF_SOURCE_READERF_ENDOFSTREAM, MF_SOURCE_READERF_ERROR, MF_VERSION, MFCreateAttributes,
        MFCreateMediaType, MFCreateSourceReaderFromMediaSource, MFEnumDeviceSources,
        MFMediaType_Video, MFSTARTUP_FULL, MFShutdown, MFStartup, MFVideoFormat_MJPG,
        MFVideoFormat_RGB32,
    };
    use windows::Win32::System::Com::{
        COINIT_MULTITHREADED, CoInitializeEx, CoTaskMemFree, CoUninitialize,
    };
    use windows::core::GUID;

    use super::{
        CAMERA_QUEUE, CameraFrame, CameraHandle, clamp_fps, clamp_quality, looks_like_jpeg,
    };

    /// Keeps COM and Media Foundation alive on the thread that uses them, in
    /// the same order a source reader expects.
    struct ComGuard {
        uninitialized: bool,
        mf_started: bool,
    }

    impl ComGuard {
        fn new() -> Result<Self, String> {
            // SAFETY: the thread is ours; CoInitializeEx may return S_FALSE if
            // this thread was already initialized, and both S_OK and S_FALSE
            // leave one reference to release in Drop.
            let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
            let uninitialized = if hr.is_ok() {
                true
            } else if hr == RPC_E_CHANGED_MODE {
                // Another apartment already exists. Media Foundation still
                // works, but we must not uninitialize someone else's COM.
                false
            } else {
                return Err(format!(
                    "COM init failed: {}",
                    windows::core::Error::from_hresult(hr)
                ));
            };

            let mut guard = Self {
                uninitialized,
                mf_started: false,
            };
            unsafe { MFStartup(MF_VERSION, MFSTARTUP_FULL) }
                .map_err(|error| format!("Media Foundation startup failed: {error}"))?;
            guard.mf_started = true;
            Ok(guard)
        }
    }

    impl Drop for ComGuard {
        fn drop(&mut self) {
            #[allow(unused_unsafe)]
            unsafe {
                if self.mf_started {
                    let _ = MFShutdown();
                }
            }
            if self.uninitialized {
                // SAFETY: paired with the successful CoInitializeEx above.
                unsafe { CoUninitialize() };
            }
        }
    }

    /// The first device source, already activated so a camera that enumerates
    /// but cannot be opened is reported as an error rather than a silent stop.
    fn first_source(devices: &[IMFActivate]) -> Result<IMFMediaSource, String> {
        let device = devices
            .first()
            .ok_or_else(|| "no camera found".to_string())?;
        // SAFETY: the activate object came from MFEnumDeviceSources and is
        // released when the vector drops.
        unsafe { device.ActivateObject::<IMFMediaSource>() }
            .map_err(|error| format!("open camera: {error}"))
    }

    /// Enumerate video capture devices. The IMFPActivate array itself is
    /// CoTaskMemAlloc'd; the interface pointers are refcounted, so copying them
    /// out and freeing only the array is the correct split of ownership.
    fn video_devices() -> Result<Vec<IMFActivate>, String> {
        unsafe {
            let mut attributes: Option<IMFAttributes> = None;
            MFCreateAttributes(&mut attributes, 1)
                .map_err(|error| format!("MFCreateAttributes: {error}"))?;
            let attributes = attributes
                .ok_or_else(|| "MFCreateAttributes returned no attributes".to_string())?;
            attributes
                .SetGUID(
                    &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE,
                    &MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID,
                )
                .map_err(|error| format!("camera device filter: {error}"))?;

            let mut array: *mut Option<IMFActivate> = ptr::null_mut();
            let mut count = 0u32;
            MFEnumDeviceSources(&attributes, &mut array, &mut count)
                .map_err(|error| format!("MFEnumDeviceSources: {error}"))?;

            let mut devices = Vec::with_capacity(count as usize);
            if !array.is_null() {
                for index in 0..count as usize {
                    // SAFETY: MFEnumDeviceSources wrote `count` pointers into
                    // the array. Reading moves the reference into the vector.
                    if let Some(device) = ptr::read(array.add(index)) {
                        devices.push(device);
                    }
                }
                CoTaskMemFree(Some(array as *const c_void));
            }
            Ok(devices)
        }
    }

    /// Ask the reader for a subtype and return the dimensions it negotiated.
    ///
    /// A native type of the same subtype is preferred so its frame size is
    /// preserved; otherwise the source reader picks a default and we read the
    /// size back from the current type.
    fn select_subtype(reader: &IMFSourceReader, subtype: &GUID) -> Result<(u32, u32), String> {
        let stream = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;

        let mut frame_size = None;
        for index in 0..512 {
            // SAFETY: the reader is live and the stream index is constant.
            let native = match unsafe { reader.GetNativeMediaType(stream, index) } {
                Ok(native) => native,
                // MF_E_NO_MORE_TYPES ends the enumeration.
                Err(_) => break,
            };
            let matches = unsafe { native.GetGUID(&MF_MT_SUBTYPE) }
                .map(|found| found == *subtype)
                .unwrap_or(false);
            if matches {
                frame_size = unsafe { native.GetUINT64(&MF_MT_FRAME_SIZE) }.ok();
                break;
            }
        }

        // SAFETY: all interfaces are live; a rejected type is reported below.
        unsafe {
            let media_type =
                MFCreateMediaType().map_err(|error| format!("camera media type: {error}"))?;
            media_type
                .SetGUID(&MF_MT_MAJOR_TYPE, &MFMediaType_Video)
                .map_err(|error| format!("camera major type: {error}"))?;
            media_type
                .SetGUID(&MF_MT_SUBTYPE, subtype)
                .map_err(|error| format!("camera subtype: {error}"))?;
            if let Some(size) = frame_size {
                media_type
                    .SetUINT64(&MF_MT_FRAME_SIZE, size)
                    .map_err(|error| format!("camera frame size: {error}"))?;
            }
            reader
                .SetCurrentMediaType(stream, None, &media_type)
                .map_err(|error| format!("camera rejects the requested format: {error}"))?;

            let current = reader
                .GetCurrentMediaType(stream)
                .map_err(|error| format!("camera current type: {error}"))?;
            let size = current
                .GetUINT64(&MF_MT_FRAME_SIZE)
                .map_err(|error| format!("camera frame size: {error}"))?;
            let width = (size >> 32) as u32;
            let height = size as u32;
            if width == 0 || height == 0 {
                return Err(format!("camera reported {width}x{height}"));
            }
            Ok((width, height))
        }
    }

    struct Source {
        reader: IMFSourceReader,
        width: u32,
        height: u32,
        /// True when the negotiated type is JPEG and samples need no encode.
        mjpg: bool,
    }

    fn open_source() -> Result<Source, String> {
        let devices = video_devices()?;
        let source = first_source(&devices)?;

        // SAFETY: the source is live. Video processing lets a camera that only
        // offers NV12/YUY2 still hand the reader RGB32.
        unsafe {
            let mut attributes: Option<IMFAttributes> = None;
            MFCreateAttributes(&mut attributes, 1)
                .map_err(|error| format!("reader attributes: {error}"))?;
            let attributes = attributes
                .ok_or_else(|| "MFCreateAttributes returned no attributes".to_string())?;
            attributes
                .SetUINT32(&MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING, 1)
                .map_err(|error| format!("reader video processing: {error}"))?;

            let reader = MFCreateSourceReaderFromMediaSource(&source, &attributes)
                .map_err(|error| format!("source reader: {error}"))?;

            // Prefer the camera's own JPEG: the wire already speaks it, so no
            // decode and no re-encode happen on the capture thread.
            if let Ok((width, height)) = select_subtype(&reader, &MFVideoFormat_MJPG) {
                return Ok(Source {
                    reader,
                    width,
                    height,
                    mjpg: true,
                });
            }

            let (width, height) = select_subtype(&reader, &MFVideoFormat_RGB32)
                .map_err(|error| format!("camera offers neither MJPG nor RGB32: {error}"))?;
            Ok(Source {
                reader,
                width,
                height,
                mjpg: false,
            })
        }
    }

    pub fn available() -> bool {
        let Ok(_com) = ComGuard::new() else {
            return false;
        };
        open_source().is_ok()
    }

    /// One RGB32 sample to JPEG. Media Foundation RGB32 is B,G,R,X in memory;
    /// a negative stride means the first row in the buffer is the bottom row.
    fn encode_rgb32(
        bytes: &[u8],
        width: u32,
        height: u32,
        stride: i32,
        quality: u8,
    ) -> Option<Vec<u8>> {
        if width == 0 || height == 0 || width > u32::from(u16::MAX) || height > u32::from(u16::MAX)
        {
            return None;
        }

        let row_bytes = width as usize * 4;
        let step = (stride.unsigned_abs() as usize).max(row_bytes);
        let needed = step.checked_mul(height as usize)?;
        if bytes.len() < needed {
            return None;
        }

        let mut pixels = Vec::with_capacity(row_bytes * height as usize);
        let top_down = stride >= 0;
        for index in 0..height as usize {
            let row = if top_down {
                index
            } else {
                height as usize - 1 - index
            };
            let start = row * step;
            pixels.extend_from_slice(&bytes[start..start + row_bytes]);
        }

        let mut jpeg = Vec::new();
        jpeg_encoder::Encoder::new(&mut jpeg, quality)
            .encode(
                &pixels,
                width as u16,
                height as u16,
                jpeg_encoder::ColorType::Bgra,
            )
            .ok()?;
        Some(jpeg)
    }

    fn capture_loop(
        source: Source,
        tx: mpsc::Sender<CameraFrame>,
        running: Arc<AtomicBool>,
        fps: u32,
        quality: u8,
    ) {
        let stream = MF_SOURCE_READER_FIRST_VIDEO_STREAM.0 as u32;
        let interval = Duration::from_secs_f64(1.0 / f64::from(fps.max(1)));
        let mut last = Instant::now();

        while running.load(Ordering::Relaxed) {
            let mut actual_stream = 0u32;
            let mut flags = 0u32;
            let mut sample: Option<IMFSample> = None;

            // SAFETY: the reader is live and owned by this thread.
            let read = unsafe {
                source.reader.ReadSample(
                    stream,
                    0,
                    Some(&mut actual_stream),
                    Some(&mut flags),
                    None,
                    Some(&mut sample),
                )
            };
            if let Err(error) = read {
                eprintln!("remote-agent: camera read: {error}");
                break;
            }
            if flags & (MF_SOURCE_READERF_ENDOFSTREAM.0 as u32) != 0 {
                break;
            }
            if flags & (MF_SOURCE_READERF_ERROR.0 as u32) != 0 {
                eprintln!("remote-agent: camera stream reported an error");
                break;
            }

            let Some(sample) = sample else {
                continue;
            };
            let captured_at = Instant::now();

            // SAFETY: the sample and its buffer are live for this block, and
            // every exit path unlocks before the buffer is released.
            let jpeg = unsafe {
                let Ok(buffer) = sample.ConvertToContiguousBuffer() else {
                    continue;
                };
                let mut data: *mut u8 = ptr::null_mut();
                let mut length = 0u32;
                if buffer.Lock(&mut data, None, Some(&mut length)).is_err() {
                    continue;
                }

                let bytes = std::slice::from_raw_parts(data, length as usize);
                let encoded = if source.mjpg {
                    looks_like_jpeg(bytes).then(|| bytes.to_vec())
                } else {
                    let stride = source
                        .reader
                        .GetCurrentMediaType(stream)
                        .ok()
                        .and_then(|media_type| media_type.GetUINT32(&MF_MT_DEFAULT_STRIDE).ok())
                        .map(|value| value as i32)
                        .unwrap_or((source.width * 4) as i32);
                    encode_rgb32(bytes, source.width, source.height, stride, quality)
                };

                let _ = buffer.Unlock();
                encoded
            };

            let Some(jpeg) = jpeg else {
                continue;
            };

            // Pace to the requested ceiling. Sleeping in short slices keeps
            // `stop` responsive at low frame rates.
            while running.load(Ordering::Relaxed) {
                let elapsed = last.elapsed();
                if elapsed >= interval {
                    break;
                }
                std::thread::sleep((interval - elapsed).min(Duration::from_millis(25)));
            }
            if !running.load(Ordering::Relaxed) {
                break;
            }
            last = Instant::now();

            match tx.try_send(CameraFrame {
                jpeg,
                width: source.width,
                height: source.height,
                captured_at,
            }) {
                Ok(()) => {}
                // The session is behind: drop this frame rather than block the
                // camera thread. The next one will be current.
                Err(tokio::sync::mpsc::error::TrySendError::Full(_)) => {}
                // The receiver is gone, so there is no one left to show it to.
                Err(tokio::sync::mpsc::error::TrySendError::Closed(_)) => break,
            }
        }
    }

    pub fn start(fps: u32, quality: u8) -> Result<CameraHandle, String> {
        let fps = clamp_fps(fps);
        let quality = clamp_quality(quality);
        let (tx, frames) = tokio::sync::mpsc::channel(CAMERA_QUEUE);
        let running = Arc::new(AtomicBool::new(true));
        let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(), String>>();

        let thread = std::thread::Builder::new()
            .name("jawn-camera".to_string())
            .spawn({
                let running = Arc::clone(&running);
                move || {
                    // COM and Media Foundation belong to the thread that reads
                    // samples, so opening the device happens here too. `start`
                    // waits for the verdict before handing back a handle.
                    let opened =
                        ComGuard::new().and_then(|com| open_source().map(|source| (com, source)));
                    match opened {
                        Ok((_com, source)) => {
                            if ready_tx.send(Ok(())).is_err() {
                                return;
                            }
                            capture_loop(source, tx, running, fps, quality);
                        }
                        Err(error) => {
                            let _ = ready_tx.send(Err(error));
                        }
                    }
                }
            })
            .map_err(|error| format!("camera thread: {error}"))?;

        match ready_rx.recv() {
            Ok(Ok(())) => Ok(CameraHandle {
                frames,
                running,
                thread: Some(thread),
            }),
            Ok(Err(error)) => {
                let _ = thread.join();
                Err(error)
            }
            Err(_) => {
                let _ = thread.join();
                Err("camera thread stopped before opening the device".to_string())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_jpeg_starts_with_its_soi_marker() {
        assert!(looks_like_jpeg(&[0xFF, 0xD8, 0xFF, 0xE0]));
        assert!(looks_like_jpeg(&[0xFF, 0xD8, 0xFF, 0xDB, 0x00]));
    }

    #[test]
    fn a_short_or_foreign_buffer_is_not_a_jpeg() {
        assert!(!looks_like_jpeg(&[]));
        assert!(!looks_like_jpeg(&[0xFF, 0xD8]));
        assert!(!looks_like_jpeg(&[0xFF, 0xD9, 0xFF, 0x00]));
    }

    #[test]
    fn fps_and_quality_are_clamped_into_what_the_wire_allows() {
        assert_eq!(clamp_fps(0), 1);
        assert_eq!(clamp_fps(1), 1);
        assert_eq!(clamp_fps(7), 7);
        assert_eq!(clamp_fps(15), 15);
        assert_eq!(clamp_fps(60), 15);

        assert_eq!(clamp_quality(0), 1);
        assert_eq!(clamp_quality(1), 1);
        assert_eq!(clamp_quality(75), 75);
        assert_eq!(clamp_quality(95), 95);
        assert_eq!(clamp_quality(200), 95);
    }

    #[test]
    fn a_camera_frame_keeps_its_picture_and_dimensions() {
        let captured_at = Instant::now();
        let frame = CameraFrame {
            jpeg: vec![0xFF, 0xD8, 0xFF, 0xE0],
            width: 640,
            height: 480,
            captured_at,
        };
        assert!(looks_like_jpeg(&frame.jpeg));
        assert_eq!((frame.width, frame.height), (640, 480));
        assert!(frame.captured_at <= Instant::now());
        assert_eq!(frame.clone().jpeg, frame.jpeg);
    }

    #[cfg(not(windows))]
    #[test]
    fn capture_is_unavailable_without_windows() {
        assert!(!available());
        let error = match CameraHandle::start(15, 75) {
            Ok(_) => panic!("camera capture should not start on this host"),
            Err(error) => error,
        };
        assert!(error.contains("Windows"), "unexpected error: {error}");
    }
}
