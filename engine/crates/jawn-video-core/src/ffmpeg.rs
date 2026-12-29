//! An ffmpeg-subprocess file source.
//!
//! Phase 0 chose GStreamer as the first codec backend (`docs/video-engine.md`
//! §3.1) and kept the ffmpeg subprocess as the fallback and the debugging path
//! (§3.1, §7). This module is that fallback: it spawns `ffmpeg` with
//! [`std::process`], asks it for raw RGBA on stdout, and hands the bytes back
//! one [`Frame`] at a time. It needs ffmpeg only at runtime, so the default
//! build stays dependency-free and the crate still compiles and tests on a
//! machine with no ffmpeg.
//!
//! It is deliberately not the fast path. A subprocess costs a copy and a pipe
//! per frame, and a seek respawns it, but it exists so a file the GStreamer
//! adapter cannot open still produces frames for the preview, and so a bug can
//! be narrowed to "does ffmpeg decode this?" in one step (§7's "codec
//! unsupported" row). The GStreamer adapter, once it lands behind the optional
//! `gst` feature, is what a real render should use.

use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStderr, ChildStdout, Command, ExitStatus, Stdio};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

use crate::source::{FrameRate, Source, SourceError, SourceInfo};
use crate::{Frame, PixelFormat, BYTES_PER_PIXEL};

/// Keep at most this much stderr text for an error message. A failing ffmpeg
/// can be chatty; the last few lines are what a person needs to act on.
const STDERR_TAIL_LIMIT: usize = 4 * 1024;

/// How much stderr to read per call in the drain thread.
const STDERR_CHUNK: usize = 512;

/// Decodes any container ffmpeg understands into RGBA [`Frame`]s.
///
/// The decode shape is fixed at construction: the caller gives the width,
/// height and frame rate, usually from [`FfmpegSource::probe`], and `ffmpeg` is
/// asked to emit exactly that many bytes per frame. The source is open-ended in
/// the [`Source`] sense (`frame_count: None`); the file's own end is what
/// returns `Ok(None)`. Dropping the source kills the child, so a caller that
/// stops early never leaks a decoder. A seek stops the child and starts a new
/// one at the target time; `-ss` before `-i` is an input seek, so the new
/// process does not decode the frames it skipped.
#[derive(Debug)]
pub struct FfmpegSource {
    width: u32,
    height: u32,
    fps: FrameRate,
    frame_bytes: usize,
    /// When set, ffmpeg scales every decoded frame to these dims before it
    /// writes the RGBA bytes, so the pipe never carries the source's own size.
    scale: Option<(u32, u32)>,
    /// When set, ffmpeg drops decoded frames to this rate before it writes the
    /// RGBA bytes. Rawvideo carries no timestamps, so the frame index Rust
    /// derives the `pts` from must advance at exactly this rate.
    fps_cap: Option<FrameRate>,
    path: PathBuf,
    child: Child,
    stdout: ChildStdout,
    stderr_reader: Option<JoinHandle<()>>,
    stderr_tail: Arc<Mutex<String>>,
    index: u64,
    finished: bool,
    /// True for a live camera input (V4L2); a camera cannot seek.
    camera: bool,
}

/// The rate the RGBA pipe actually carries: the cap when one is set, else the
/// source's own rate. Frame `n`'s PTS is derived from this rate, so it must be
/// the emitted one, never the source's when a cap is in force.
fn emitted_fps(fps: FrameRate, fps_cap: Option<FrameRate>) -> FrameRate {
	fps_cap.unwrap_or(fps)
}

impl FfmpegSource {
    /// Spawn `ffmpeg` for `path` producing `width * height * 4` RGBA bytes per
    /// frame.
    ///
    /// A zero width or height is [`SourceError::InvalidConfig`]; a missing
    /// `ffmpeg` is [`SourceError::Io`] naming the command. The child's stderr
    /// is drained into a small bounded tail, which is folded into the error if
    /// decoding fails.
    pub fn new(
        path: impl Into<PathBuf>,
        width: u32,
        height: u32,
        fps: FrameRate,
    ) -> Result<Self, SourceError> {
        Self::open(path.into(), width, height, fps, None, None)
    }

    /// Like [`FfmpegSource::new`], but asks ffmpeg to scale the decoded picture
    /// to `width`x`height`.
    ///
    /// The caller has already computed an even, aspect-preserving size (Music's
    /// `max_height` cap). ffmpeg writes exactly that many bytes per frame, so
    /// the effects, the sinks and the RGBA pipe never see the taller source.
    /// [`FfmpegSource::describe`] reports the capped shape, because that is
    /// what the frames carry.
    pub fn scaled(
        path: impl Into<PathBuf>,
        width: u32,
        height: u32,
        fps: FrameRate,
    ) -> Result<Self, SourceError> {
        Self::open(path.into(), width, height, fps, Some((width, height)), None)
    }

    /// Like [`FfmpegSource::new`], but asks ffmpeg to drop frames to `fps_cap`.
    ///
    /// The cap never raises the source's rate: the caller passes a rate already
    /// chosen by [`FrameRate::capped`]. ffmpeg's `fps` filter is a constant-rate
    /// resampler, so frame *n* on the pipe is still the frame due at
    /// `n / fps_cap` and Rust's derived `pts` stays correct.
    pub fn capped(
        path: impl Into<PathBuf>,
        width: u32,
        height: u32,
        fps: FrameRate,
        fps_cap: FrameRate,
    ) -> Result<Self, SourceError> {
        Self::open(path.into(), width, height, fps, None, Some(fps_cap))
    }

    /// Open a live V4L2 camera on `device` through one ffmpeg child.
    ///
    /// The camera is captured at `width`x`height`, `fps` and handed back as
    /// tightly packed RGBA, the same frame contract a file decode uses. A
    /// camera has no seek and no probe: the caller names the mode, and a
    /// missing camera or ffmpeg is a [`SourceError::Io`] when the source is
    /// built.
    pub fn camera(
        device: impl Into<PathBuf>,
        width: u32,
        height: u32,
        fps: FrameRate,
    ) -> Result<Self, SourceError> {
        Self::open_camera(device.into(), width, height, fps)
    }

    /// Like [`FfmpegSource::scaled`], but also drops frames to `fps_cap`.
    pub fn scaled_capped(
        path: impl Into<PathBuf>,
        width: u32,
        height: u32,
        fps: FrameRate,
        fps_cap: FrameRate,
    ) -> Result<Self, SourceError> {
        Self::open(
            path.into(),
            width,
            height,
            fps,
            Some((width, height)),
            Some(fps_cap),
        )
    }

    fn open(
        path: PathBuf,
        width: u32,
        height: u32,
        fps: FrameRate,
        scale: Option<(u32, u32)>,
        fps_cap: Option<FrameRate>,
    ) -> Result<Self, SourceError> {
        if width == 0 || height == 0 {
            return Err(SourceError::InvalidConfig(
                "ffmpeg source needs a non-zero width and height".to_string(),
            ));
        }
        let frame_bytes = (width as usize)
            .checked_mul(height as usize)
            .and_then(|pixels| pixels.checked_mul(BYTES_PER_PIXEL))
            .ok_or_else(|| {
                SourceError::InvalidConfig(
                    "ffmpeg frame dimensions overflow the address space".to_string(),
                )
            })?;
        let spawned = spawn_ffmpeg(&path, 0.0, scale, fps_cap)?;

        Ok(Self {
            width,
            height,
            fps: emitted_fps(fps, fps_cap),
            frame_bytes,
            scale,
            fps_cap,
            path,
            child: spawned.child,
            stdout: spawned.stdout,
            stderr_reader: Some(spawned.stderr_reader),
            stderr_tail: spawned.stderr_tail,
            index: 0,
            finished: false,
            camera: false,
        })
    }

    fn open_camera(
        device: PathBuf,
        width: u32,
        height: u32,
        fps: FrameRate,
    ) -> Result<Self, SourceError> {
        if width == 0 || height == 0 {
            return Err(SourceError::InvalidConfig(
                "camera source needs a non-zero width and height".to_string(),
            ));
        }
        let frame_bytes = (width as usize)
            .checked_mul(height as usize)
            .and_then(|pixels| pixels.checked_mul(BYTES_PER_PIXEL))
            .ok_or_else(|| {
                SourceError::InvalidConfig(
                    "camera frame dimensions overflow the address space".to_string(),
                )
            })?;
        let spawned = spawn_ffmpeg_args(camera_arguments(&device, width, height, fps))?;
        Ok(Self {
            width,
            height,
            fps,
            frame_bytes,
            scale: None,
            fps_cap: None,
            path: device,
            child: spawned.child,
            stdout: spawned.stdout,
            stderr_reader: Some(spawned.stderr_reader),
            stderr_tail: spawned.stderr_tail,
            index: 0,
            finished: false,
            camera: true,
        })
    }

    /// Probe the first video stream's width, height and rational frame rate
    /// with `ffprobe`.
    ///
    /// The result is a [`SourceInfo`] with [`PixelFormat::Rgba8`] and
    /// `frame_count: None`, ready to hand to [`FfmpegSource::new`]. A file with
    /// no video stream, or one whose `r_frame_rate` is not a ratio, is
    /// [`SourceError::InvalidConfig`]; a missing `ffprobe` is
    /// [`SourceError::Io`] naming the command.
    pub fn probe(path: impl AsRef<Path>) -> Result<SourceInfo, SourceError> {
        let output = Command::new("ffprobe")
            .arg("-v")
            .arg("error")
            .arg("-select_streams")
            .arg("v:0")
            .arg("-show_entries")
            .arg("stream=width,height,r_frame_rate")
            .arg("-of")
            .arg("default=noprint_wrappers=1:nokey=0")
            .arg(path.as_ref())
            .stdin(Stdio::null())
            .output()
            .map_err(|error| spawn_error("ffprobe", error))?;

        if !output.status.success() {
            let tail = String::from_utf8_lossy(&output.stderr);
            let tail = tail.trim();
            let detail = if tail.is_empty() {
                String::new()
            } else {
                format!(": {tail}")
            };
            return Err(SourceError::Io(format!(
                "ffprobe could not read the file{detail}"
            )));
        }

        let text = String::from_utf8_lossy(&output.stdout);
        parse_probe_output(&text)
    }

    /// Fill `data` from stdout up to one whole frame, treating a short read
    /// as EOF rather than an error so the caller can tell "ended" from
    /// "ended mid-frame". `read_to_end` fills the vector's spare capacity
    /// directly (the caller reserves a frame), so no byte is zero-initialized
    /// and then overwritten; retrying after an interrupt keeps whatever the
    /// interrupted read already appended.
    fn read_frame(&mut self, data: &mut Vec<u8>) -> io::Result<usize> {
        loop {
            let remaining = self.frame_bytes.saturating_sub(data.len()) as u64;
            match self
                .stdout
                .by_ref()
                .take(remaining)
                .read_to_end(data)
            {
                Ok(_) => return Ok(data.len()),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            }
        }
    }

    /// Reap the child, join the stderr drain and return the bounded tail.
    ///
    /// `kill` is used for a source that is stopping early or after a read
    /// error; a clean end of stdout lets the child exit on its own.
    fn finish_child(&mut self, kill: bool) -> (Option<ExitStatus>, String) {
        if kill {
            let _ = self.child.kill();
        }
        let status = self.child.wait().ok();
        if let Some(reader) = self.stderr_reader.take() {
            let _ = reader.join();
        }
        let tail = match self.stderr_tail.lock() {
            Ok(guard) => guard.clone(),
            Err(poisoned) => poisoned.into_inner().clone(),
        };
        (status, tail)
    }
}

impl Source for FfmpegSource {
    fn name(&self) -> &'static str {
        if self.camera {
            "camera"
        } else {
            "ffmpeg"
        }
    }

    fn next_frame(&mut self) -> Result<Option<Frame>, SourceError> {
        if self.finished {
            return Ok(None);
        }

        // Reserve the frame without zero-initializing it; `read_frame`
        // fills the spare capacity from the pipe. This crate carries no
        // `unsafe`, so `read_to_end` into reserved capacity is the safe
        // spelling of a spare-capacity fill.
        let mut data = Vec::with_capacity(self.frame_bytes);
        let filled = match self.read_frame(&mut data) {
            Ok(filled) => filled,
            Err(error) => {
                self.finished = true;
                let (_, tail) = self.finish_child(true);
                return Err(io_with_tail(
                    format!("could not read from ffmpeg: {error}"),
                    &tail,
                ));
            }
        };

        if filled == 0 {
            // A clean frame boundary. Reap the child so it does not linger as
            // a zombie when the caller stops after the last frame.
            self.finished = true;
            let (status, tail) = self.finish_child(false);
            return match status {
                Some(status) if status.success() => Ok(None),
                Some(status) => Err(io_with_tail(
                    format!("ffmpeg exited with {status} while decoding"),
                    &tail,
                )),
                None => Err(io_with_tail("could not wait for ffmpeg".to_string(), &tail)),
            };
        }

        if filled < self.frame_bytes {
            self.finished = true;
            let (status, tail) = self.finish_child(true);
            let status = match status {
                Some(status) => status.to_string(),
                None => "unknown status".to_string(),
            };
            return Err(io_with_tail(
                format!(
                    "ffmpeg ended mid-frame: {filled} of {} bytes ({status})",
                    self.frame_bytes
                ),
                &tail,
            ));
        }

        let pts = self.fps.frame_duration_ns(self.index);
        let stride = self.width as usize * BYTES_PER_PIXEL;
        let frame =
            Frame::from_rgba(self.width, self.height, stride, pts, data).map_err(|error| {
                SourceError::InvalidConfig(format!("ffmpeg produced an unusable frame: {error}"))
            })?;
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

    /// Restart ffmpeg at `pts_ns` with an input seek.
    ///
    /// The old child is stopped and reaped first, so only one decoder is ever
    /// alive. The frame index is restored to the target so the hand-derived
    /// `pts` of the first new frame matches the seek position. A target at or
    /// before zero starts from the beginning.
    fn seek_to(&mut self, pts_ns: i64) -> Result<(), SourceError> {
        if self.camera {
            return Err(SourceError::InvalidConfig(
                "a camera source cannot seek".to_string(),
            ));
        }
        let target = pts_ns.max(0);
        // Stop and reap a live decoder exactly once; a finished one was already
        // reaped by `next_frame`.
        if !self.finished {
            let _ = self.finish_child(true);
        }
        self.finished = true;
        let seconds = target as f64 / 1_000_000_000.0;
        let spawned = spawn_ffmpeg(&self.path, seconds, self.scale, self.fps_cap)?;
        self.child = spawned.child;
        self.stdout = spawned.stdout;
        self.stderr_reader = Some(spawned.stderr_reader);
        self.stderr_tail = spawned.stderr_tail;
        self.index = self.fps.index_at_pts_ns(target);
        self.finished = false;
        Ok(())
    }
}

impl Drop for FfmpegSource {
    fn drop(&mut self) {
        if !self.finished {
            self.finished = true;
            let _ = self.finish_child(true);
        }
    }
}

/// Turn a failed spawn into an error that names the missing program.
fn spawn_error(command: &str, error: io::Error) -> SourceError {
    match error.kind() {
        io::ErrorKind::NotFound => SourceError::Io(format!(
            "cannot find `{command}` on PATH; install ffmpeg to decode files"
        )),
        _ => SourceError::Io(format!("could not start `{command}`: {error}")),
    }
}

/// A freshly spawned ffmpeg and its pipes.
struct Spawned {
    child: Child,
    stdout: ChildStdout,
    stderr_reader: JoinHandle<()>,
    stderr_tail: Arc<Mutex<String>>,
}

/// Spawn `ffmpeg` for `path`, optionally seeking to `start_seconds` before it
/// opens the input.
///
/// One helper serves [`FfmpegSource::new`] and [`FfmpegSource::seek_to`], so the
/// argument list and the pipe setup cannot drift between them. A zero start
/// leaves `-ss` off entirely, keeping the first-spawn command unchanged.
fn spawn_ffmpeg(
    path: &Path,
    start_seconds: f64,
    scale: Option<(u32, u32)>,
    fps_cap: Option<FrameRate>,
) -> Result<Spawned, SourceError> {
    let arguments = decode_arguments(
        path,
        start_seconds,
        crate::hwaccel::decode_enabled(),
        scale,
        fps_cap,
    );
    spawn_ffmpeg_args(arguments)
}

/// Spawn one ffmpeg child for an already built argument list.
fn spawn_ffmpeg_args(arguments: Vec<String>) -> Result<Spawned, SourceError> {
    let mut command = Command::new("ffmpeg");
    command
        .args(&arguments)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());

    let mut child = command
        .spawn()
        .map_err(|error| spawn_error("ffmpeg", error))?;

    let stdout = match child.stdout.take() {
        Some(stdout) => stdout,
        None => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(SourceError::Io(
                "ffmpeg did not expose its stdout".to_string(),
            ));
        }
    };
    let stderr = match child.stderr.take() {
        Some(stderr) => stderr,
        None => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(SourceError::Io(
                "ffmpeg did not expose its stderr".to_string(),
            ));
        }
    };
    let (stderr_tail, stderr_reader) = drain_stderr(stderr);

    Ok(Spawned {
        child,
        stdout,
        stderr_reader,
        stderr_tail,
    })
}

/// The ffmpeg argument list that decodes `path` to raw RGBA on stdout.
///
/// Pure so a test can pin the decode contract without spawning a process. The
/// list is the first-spawn shape unchanged; when `hw` is set it inserts
/// `-hwaccel auto` just before `-i`, letting ffmpeg use a hardware decoder when
/// the box has one and silently fall back to software when it does not. A zero
/// start leaves `-ss` off, so the list stays byte-identical to the old one when
/// hardware is disabled and no scale is asked for.
///
/// `scale` is the program cap's even target size, and `fps_cap` is the source's
/// rate already capped by the plan. Both are output options, so they follow
/// `-i`; ffmpeg then hands back exactly the capped frame instead of the
/// source's taller or faster one. The two share one `-vf` list because ffmpeg
/// takes a single filtergraph per output.
///
/// The rate cap uses the `fps` filter, not `-r`: rawvideo carries no
/// timestamps, so Rust re-derives each frame's `pts` from its index. `fps` is a
/// constant-rate resampler that drops frames at decode while frame *n* stays the
/// frame due at `n / rate`; `-r` would retime the pipe without that guarantee.
fn decode_arguments(
    path: &Path,
    start_seconds: f64,
    hw: bool,
    scale: Option<(u32, u32)>,
    fps_cap: Option<FrameRate>,
) -> Vec<String> {
    let mut args: Vec<String> = ["-nostdin", "-hide_banner", "-loglevel", "error"]
        .iter()
        .map(|part| part.to_string())
        .collect();
    if start_seconds > 0.0 {
        args.push("-ss".to_string());
        args.push(format!("{start_seconds}"));
    }
    // `-hwaccel` is an input option, so it must sit before `-i`.
    if hw {
        args.push("-hwaccel".to_string());
        args.push("auto".to_string());
    }
    args.push("-i".to_string());
    args.push(path.to_string_lossy().into_owned());
    let mut filters: Vec<String> = Vec::new();
    if let Some((width, height)) = scale {
        filters.push(format!("scale={width}:{height}"));
    }
    if let Some(cap) = fps_cap {
        filters.push(format!("fps={}/{}", cap.numerator, cap.denominator));
    }
    if !filters.is_empty() {
        args.push("-vf".to_string());
        args.push(filters.join(","));
    }
    args.extend(
        ["-f", "rawvideo", "-pix_fmt", "rgba", "-"]
            .iter()
            .map(|part| part.to_string()),
    );
    args
}

/// The ffmpeg argument list for a live V4L2 camera.
///
/// The input options select the device, its capture mode and its rate; the
/// output is raw RGBA on stdout, exactly like a file decode. `-an` keeps the
/// pipe video-only. Kept pure so a test can pin the capture contract without
/// a camera or ffmpeg on the machine.
fn camera_arguments(device: &Path, width: u32, height: u32, fps: FrameRate) -> Vec<String> {
    let mut args: Vec<String> = ["-nostdin", "-hide_banner", "-loglevel", "error"]
        .iter()
        .map(|part| part.to_string())
        .collect();
    args.push("-f".to_string());
    args.push("v4l2".to_string());
    args.push("-framerate".to_string());
    args.push(format!("{}/{}", fps.numerator, fps.denominator));
    args.push("-video_size".to_string());
    args.push(format!("{width}x{height}"));
    args.push("-i".to_string());
    args.push(device.to_string_lossy().into_owned());
    // A v4l2 driver only picks the nearest discrete mode, so a requested rate
    // the sensor does not list (e.g. 10 fps on a 15/30 camera) would run fast
    // and burn CPU. Drop to the requested rate with the fps filter.
    args.push("-vf".to_string());
    args.push(format!("fps={}/{}", fps.numerator, fps.denominator));
    args.extend(
        ["-an", "-f", "rawvideo", "-pix_fmt", "rgba", "-"]
            .iter()
            .map(|part| part.to_string()),
    );
    args
}

/// Append a non-empty stderr tail to an error message.
fn io_with_tail(message: String, tail: &str) -> SourceError {
    let tail = tail.trim();
    if tail.is_empty() {
        SourceError::Io(message)
    } else {
        SourceError::Io(format!("{message}: {tail}"))
    }
}

/// Read the child's stderr in the background and remember a bounded tail.
///
/// A pipe that is never drained can block ffmpeg once its buffer fills, so the
/// reader runs on its own thread. Only the last [`STDERR_TAIL_LIMIT`] bytes are
/// kept; the whole log is not needed to tell a person what failed.
fn drain_stderr(stderr: ChildStderr) -> (Arc<Mutex<String>>, JoinHandle<()>) {
    let tail = Arc::new(Mutex::new(String::new()));
    let sink = Arc::clone(&tail);
    let handle = std::thread::spawn(move || {
        let mut stderr = stderr;
        let mut collected: Vec<u8> = Vec::new();
        let mut chunk = [0u8; STDERR_CHUNK];
        loop {
            match stderr.read(&mut chunk) {
                Ok(0) | Err(_) => break,
                Ok(read) => {
                    collected.extend_from_slice(&chunk[..read]);
                    if collected.len() > STDERR_TAIL_LIMIT {
                        let excess = collected.len() - STDERR_TAIL_LIMIT;
                        collected.drain(..excess);
                    }
                }
            }
        }
        let text = String::from_utf8_lossy(&collected).into_owned();
        match sink.lock() {
            Ok(mut guard) => *guard = text,
            Err(poisoned) => *poisoned.into_inner() = text,
        }
    });
    (tail, handle)
}

/// Parse `ffprobe`'s `key=value` output into a [`SourceInfo`].
///
/// Kept pure so the shapes ffprobe emits — and the ways it can be wrong — are
/// unit-tested without spawning a process.
fn parse_probe_output(text: &str) -> Result<SourceInfo, SourceError> {
    let mut width = None;
    let mut height = None;
    let mut rate: Option<&str> = None;

    for line in text.lines() {
        let Some((key, value)) = line.split_once('=') else {
            continue;
        };
        let value = value.trim();
        match key.trim() {
            "width" => width = value.parse::<u32>().ok(),
            "height" => height = value.parse::<u32>().ok(),
            "r_frame_rate" => rate = Some(value),
            _ => {}
        }
    }

    let (Some(width), Some(height)) = (width, height) else {
        return Err(SourceError::InvalidConfig(
            "the file has no video stream ffprobe could read".to_string(),
        ));
    };
    if width == 0 || height == 0 {
        return Err(SourceError::InvalidConfig(format!(
            "the video stream reports an unusable size {width}x{height}"
        )));
    }
    let Some(rate) = rate else {
        return Err(SourceError::InvalidConfig(
            "the video stream has no r_frame_rate".to_string(),
        ));
    };
    let fps = parse_frame_rate(rate)
        .ok_or_else(|| SourceError::InvalidConfig(format!("unparseable r_frame_rate {rate:?}")))?;

    Ok(SourceInfo {
        format: PixelFormat::Rgba8,
        width,
        height,
        fps,
        frame_count: None,
    })
}

/// Parse an `r_frame_rate` such as `30/1` or `30000/1001`.
///
/// A zero numerator or denominator has no timeline, so it is rejected rather
/// than passed to [`FrameRate::new`], which asserts.
fn parse_frame_rate(value: &str) -> Option<FrameRate> {
    let (numerator, denominator) = value.trim().split_once('/')?;
    let numerator = numerator.trim().parse::<u32>().ok()?;
    let denominator = denominator.trim().parse::<u32>().ok()?;
    if numerator == 0 || denominator == 0 {
        return None;
    }
    Some(FrameRate::new(numerator, denominator))
}

/// How a decoded preview frame lines up with the engine master clock.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FrameClockAction {
    /// Within one frame of the clock: present the frame.
    Present,
    /// More than one frame early (PTS ahead of the clock): hold it.
    Wait,
    /// More than one frame late (PTS behind the clock): skip to catch up.
    Drop,
}

/// The decode-to-clock sync decision for one preview frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameClockSync {
    pub action: FrameClockAction,
    /// frame PTS minus master clock, ns; positive early/ahead, negative late/behind.
    pub drift_ns: i64,
    /// Whole frames late beyond the one-frame tolerance, when dropping.
    pub late_frames: i64,
    /// Whole frames early beyond the one-frame tolerance, when waiting.
    pub early_frames: i64,
}

/// Align a decoded frame's timeline PTS to the engine master clock.
///
/// `frame_pts_ns` is the PTS `next_frame` derives from the decoded index;
/// `clock_ns` is the engine master position on the same timeline; `frame_ns` is
/// one frame's duration. The P7 acceptance seam is picture within one frame of
/// the timeline: within +/- one frame the frame is presented; more than one
/// frame early waits; more than one frame late is dropped so preview catches up
/// instead of showing stale video. Pure: no ffmpeg child, surface or clock.
pub fn frame_clock_sync(frame_pts_ns: i64, clock_ns: i64, frame_ns: i64) -> FrameClockSync {
    let duration = frame_ns.max(1);
    let drift = frame_pts_ns.saturating_sub(clock_ns);
    if drift > duration {
        let early = (drift / duration).max(1);
        FrameClockSync { action: FrameClockAction::Wait, drift_ns: drift, late_frames: 0, early_frames: early }
    } else if drift < -duration {
        let behind = -drift;
        let late = (behind / duration).max(1);
        FrameClockSync { action: FrameClockAction::Drop, drift_ns: drift, late_frames: late, early_frames: 0 }
    } else {
        FrameClockSync { action: FrameClockAction::Present, drift_ns: drift, late_frames: 0, early_frames: 0 }
    }
}

#[cfg(test)]
mod clock_sync_tests {
    use super::*;

    // One 30 fps frame in nanoseconds.
    const FPS30: i64 = 33_333_333;

    #[test]
    fn a_frame_on_the_clock_is_present() {
        let s = frame_clock_sync(1_000_000_000, 1_000_000_000, FPS30);
        assert_eq!(s.action, FrameClockAction::Present);
        assert_eq!(s.drift_ns, 0);
        assert_eq!(s.late_frames, 0);
        assert_eq!(s.early_frames, 0);
    }

    #[test]
    fn late_within_one_frame_still_presents() {
        // 20 ms late at 30 fps is inside the 33.3 ms one-frame tolerance.
        let s = frame_clock_sync(1_000_000_000, 1_020_000_000, FPS30);
        assert_eq!(s.action, FrameClockAction::Present);
        assert!(s.drift_ns < 0);
    }

    #[test]
    fn early_within_one_frame_still_presents() {
        let s = frame_clock_sync(1_020_000_000, 1_000_000_000, FPS30);
        assert_eq!(s.action, FrameClockAction::Present);
    }

    #[test]
    fn more_than_one_frame_late_drops_to_catch_up() {
        // 100 ms late is about three 30 fps frames behind the engine clock.
        let s = frame_clock_sync(1_000_000_000, 1_100_000_000, FPS30);
        assert_eq!(s.action, FrameClockAction::Drop);
        assert!(s.late_frames >= 2, "late_frames={}", s.late_frames);
        assert_eq!(s.early_frames, 0);
    }

    #[test]
    fn more_than_one_frame_early_waits() {
        // PTS 200 ms ahead of the clock: the decoder is early; hold the frame.
        let s = frame_clock_sync(1_200_000_000, 1_000_000_000, FPS30);
        assert_eq!(s.action, FrameClockAction::Wait);
        assert!(s.early_frames >= 2, "early_frames={}", s.early_frames);
        assert_eq!(s.late_frames, 0);
    }

    #[test]
    fn exactly_one_frame_off_is_the_tolerance_edge_and_presents() {
        let late = frame_clock_sync(1_000_000_000 - FPS30, 1_000_000_000, FPS30);
        assert_eq!(late.action, FrameClockAction::Present);
        let early = frame_clock_sync(1_000_000_000 + FPS30, 1_000_000_000, FPS30);
        assert_eq!(early.action, FrameClockAction::Present);
    }

    #[test]
    fn a_zero_frame_duration_is_clamped_without_dividing_by_zero() {
        // duration clamps to 1 ns; a late frame still classifies and divides by 1.
        let s = frame_clock_sync(0, 100, 0);
        assert_eq!(s.action, FrameClockAction::Drop);
        assert_eq!(s.late_frames, 100);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(text: &str) -> Result<SourceInfo, SourceError> {
        parse_probe_output(text)
    }

    #[test]
    fn a_whole_frame_rate_parses() {
        let info = parse("width=1920\nheight=1080\nr_frame_rate=30/1\n").expect("video stream");
        assert_eq!(info.format, PixelFormat::Rgba8);
        assert_eq!(info.width, 1920);
        assert_eq!(info.height, 1080);
        assert_eq!(info.fps, FrameRate::new(30, 1));
        assert_eq!(info.frame_count, None);
    }

    #[test]
    fn a_rational_frame_rate_keeps_its_denominator() {
        let info = parse("width=4\nheight=4\nr_frame_rate=30000/1001\n").expect("video stream");
        assert_eq!(info.fps, FrameRate::new(30_000, 1_001));
        assert!((info.fps.as_f64() - 29.970_029_970_029_97).abs() < 1e-9);
    }

    #[test]
    fn a_template_with_no_video_stream_is_rejected() {
        for text in ["", "codec_name=h264\ncodec_type=audio\n"] {
            let error = parse(text).expect_err("no video stream");
            assert!(matches!(error, SourceError::InvalidConfig(_)));
        }
    }

    #[test]
    fn a_garbage_rate_is_rejected_with_its_value_named() {
        let error =
            parse("width=4\nheight=4\nr_frame_rate=fast/quick\n").expect_err("an unparseable rate");
        match error {
            SourceError::InvalidConfig(message) => {
                assert!(message.contains("r_frame_rate"), "message was {message:?}");
            }
            other => panic!("wrong error: {other:?}"),
        }

        // A 0/0 rate is what ffprobe prints when it has no timing at all.
        let error = parse("width=4\nheight=4\nr_frame_rate=0/0\n").expect_err("a zero rate");
        assert!(matches!(error, SourceError::InvalidConfig(_)));
    }

    #[test]
    fn a_rate_cap_is_the_rate_the_frames_carry() {
        let source = FrameRate::hz(25);
        let cap = FrameRate::hz(24);
        assert_eq!(emitted_fps(source, Some(cap)), cap, "a capped pipe emits at the cap");
        assert_eq!(emitted_fps(source, None), source, "an uncapped pipe emits at the source");
        // Frame n is due at n / emitted rate, so the PTS is the cap's.
        assert_eq!(cap.frame_duration_ns(24), 1_000_000_000);
    }

    #[test]
    fn new_rejects_a_zero_dimension_before_spawning() {
        for (width, height) in [(0, 4), (4, 0), (0, 0)] {
            let error = FfmpegSource::new("/nonexistent", width, height, FrameRate::hz(2))
                .expect_err("zero dimension");
            assert!(matches!(error, SourceError::InvalidConfig(_)));
        }
    }

    fn command_available(name: &str) -> bool {
        Command::new(name)
            .arg("-version")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .map(|status| status.success())
            .unwrap_or(false)
    }

    /// A temp directory that removes itself even if an assertion panics.
    struct TempDir {
        path: PathBuf,
    }

    impl TempDir {
        fn new(label: &str) -> Self {
            let nanos = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|duration| duration.as_nanos())
                .unwrap_or(0);
            let path = std::env::temp_dir().join(format!(
                "jawn-video-ffmpeg-{label}-{}-{nanos}",
                std::process::id()
            ));
            std::fs::create_dir_all(&path).expect("create temp dir");
            Self { path }
        }
    }

    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.path);
        }
    }

    /// Probe and decode a fixture, checking the frame contract on every frame.
    fn assert_decodes(path: &Path) {
        let info = FfmpegSource::probe(path).expect("probe the fixture");
        assert_eq!(info.format, PixelFormat::Rgba8);
        assert_eq!(info.width, 4);
        assert_eq!(info.height, 4);
        assert_eq!(info.frame_count, None);
        assert!(
            (info.fps.as_f64() - 2.0).abs() < 1e-6,
            "unexpected rate {:?}",
            info.fps
        );

        let mut source =
            FfmpegSource::new(path, info.width, info.height, info.fps).expect("spawn ffmpeg");
        let mut count = 0usize;
        loop {
            match source.next_frame().expect("decode a frame") {
                Some(frame) => {
                    assert_eq!(frame.width(), 4);
                    assert_eq!(frame.height(), 4);
                    assert_eq!(frame.stride(), 16);
                    assert_eq!(frame.data().len(), 4 * 4 * 4);
                    count += 1;
                }
                None => break,
            }
        }
        assert!(count >= 1, "no frames decoded from {}", path.display());
    }

    #[test]
    fn probe_and_decode_a_tiny_mp4_when_ffmpeg_is_installed() {
        if !command_available("ffmpeg") || !command_available("ffprobe") {
            eprintln!("skipping: ffmpeg and/or ffprobe is not on PATH");
            return;
        }
        let dir = TempDir::new("mp4");
        let clip = dir.path.join("clip.mp4");
        let status = Command::new("ffmpeg")
            .args([
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc=size=4x4:rate=2:duration=1",
                "-pix_fmt",
                "yuv420p",
            ])
            .arg(&clip)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .expect("run ffmpeg to build the mp4 fixture");
        assert!(status.success(), "ffmpeg could not build the mp4 fixture");

        assert_decodes(&clip);
    }

    #[test]
    fn the_same_source_decodes_an_avi_container() {
        if !command_available("ffmpeg") || !command_available("ffprobe") {
            eprintln!("skipping: ffmpeg and/or ffprobe is not on PATH");
            return;
        }
        let dir = TempDir::new("avi");
        let clip = dir.path.join("clip.avi");
        let status = Command::new("ffmpeg")
            .args([
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc=size=4x4:rate=2:duration=1",
                "-pix_fmt",
                "yuv420p",
                "-c:v",
                "mpeg4",
            ])
            .arg(&clip)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .expect("run ffmpeg to build the avi fixture");
        assert!(status.success(), "ffmpeg could not build the avi fixture");

        assert_decodes(&clip);
    }

    #[test]
    fn a_seek_restarts_the_decoder_near_the_target() {
        if !command_available("ffmpeg") {
            eprintln!("skipping: ffmpeg is not on PATH");
            return;
        }
        let dir = TempDir::new("seek");
        let clip = dir.path.join("clip.mp4");
        let status = Command::new("ffmpeg")
            .args([
                "-y",
                "-f",
                "lavfi",
                "-i",
                "testsrc=size=4x4:rate=30:duration=2",
                "-pix_fmt",
                "yuv420p",
            ])
            .arg(&clip)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .expect("run ffmpeg to build the seek fixture");
        assert!(status.success(), "ffmpeg could not build the seek fixture");

        let mut source = FfmpegSource::new(&clip, 4, 4, FrameRate::hz(30)).expect("spawn ffmpeg");
        // One frame first, so the seek replaces a decoder that has started.
        source
            .next_frame()
            .expect("decode a frame")
            .expect("a frame");
        source
            .seek_to(1_000_000_000)
            .expect("the ffmpeg source can seek");
        let frame = source
            .next_frame()
            .expect("decode after the seek")
            .expect("a frame after the seek");
        assert!(
            (frame.pts() - 1_000_000_000).abs() <= 100_000_000,
            "pts {} is not near 1 s",
            frame.pts()
        );
    }

    #[test]
    fn decode_arguments_add_hwaccel_auto_only_when_hardware_is_on() {
        let path = Path::new("/tmp/movie.mp4");
        let software = decode_arguments(path, 0.0, false, None, None);
        assert!(
            !software.contains(&"-hwaccel".to_string()),
            "software decode has no hwaccel flag: {software:?}"
        );
        // The first-spawn list is otherwise unchanged: raw RGBA on stdout.
        assert_eq!(software[0], "-nostdin");
        assert_eq!(software.last().map(String::as_str), Some("-"));
        let input = software
            .iter()
            .position(|a| a == "-i")
            .expect("an input flag");
        assert_eq!(software[input + 1], "/tmp/movie.mp4");

        let hardware = decode_arguments(path, 0.0, true, None, None);
        let hwaccel = hardware
            .iter()
            .position(|a| a == "-hwaccel")
            .expect("a hwaccel flag");
        assert_eq!(hardware[hwaccel + 1], "auto");
        let input = hardware
            .iter()
            .position(|a| a == "-i")
            .expect("an input flag");
        assert!(hwaccel < input, "-hwaccel must precede its input");
    }

    #[test]
    fn decode_arguments_scale_the_cap_only_when_asked() {
        let path = Path::new("/tmp/movie.mp4");
        // No cap: exactly the old list, with no filter at all.
        assert!(!decode_arguments(path, 0.0, false, None, None).contains(&"-vf".to_string()));

        let args = decode_arguments(path, 0.0, false, Some((1280, 720)), None);
        let filter = args
            .iter()
            .position(|a| a == "-vf")
            .expect("a scale filter");
        assert_eq!(args[filter + 1], "scale=1280:720");
        let input = args.iter().position(|a| a == "-i").expect("an input flag");
        assert!(filter > input, "-vf is an output option and follows -i");
        assert_eq!(args.last().map(String::as_str), Some("-"));
    }

    #[test]
    fn decode_arguments_cap_the_rate_with_the_fps_filter() {
        let path = Path::new("/tmp/movie.mp4");

        // A rate-only cap still writes one `-vf`, using `fps`, never `-r`.
        let args = decode_arguments(path, 0.0, false, None, Some(FrameRate::hz(24)));
        let filter = args.iter().position(|a| a == "-vf").expect("an fps filter");
        assert_eq!(args[filter + 1], "fps=24/1");
        assert!(
            !args.contains(&"-r".to_string()),
            "rawvideo keeps no retime flag"
        );

        // Scale and rate share the one filtergraph, scale first.
        let args = decode_arguments(path, 0.0, false, Some((1280, 720)), Some(FrameRate::hz(24)));
        let filter = args
            .iter()
            .position(|a| a == "-vf")
            .expect("a combined filter");
        assert_eq!(args[filter + 1], "scale=1280:720,fps=24/1");
        assert_eq!(
            args.iter().filter(|a| *a == "-vf").count(),
            1,
            "one -vf list only"
        );

        // A rational cap keeps its exact denominator.
        let args = decode_arguments(path, 0.0, false, None, Some(FrameRate::new(24_000, 1_001)));
        let filter = args.iter().position(|a| a == "-vf").expect("an fps filter");
        assert_eq!(args[filter + 1], "fps=24000/1001");
    }

    #[test]
    fn camera_arguments_capture_the_named_v4l2_mode_as_rgba() {
        let device = Path::new("/dev/video2");
        let args = camera_arguments(device, 640, 480, FrameRate::hz(10));
        let joined = args.join(" ");
        assert!(
            args.windows(2).any(|w| w == ["-f", "v4l2"]),
            "the input is a v4l2 device: {joined}"
        );
        assert!(
            args.windows(2).any(|w| w == ["-framerate", "10/1"]),
            "the capture rate is named before the input: {joined}"
        );
        assert!(
            args.windows(2).any(|w| w == ["-video_size", "640x480"]),
            "the capture mode is named before the input: {joined}"
        );
        let input = args.iter().position(|a| a == "-i").expect("an input flag");
        assert_eq!(args[input + 1], "/dev/video2");
        assert!(
            args.windows(2).any(|w| w == ["-vf", "fps=10/1"]),
            "the requested rate is enforced after the input: {joined}"
        );
        assert!(args.contains(&"-an".to_string()), "the camera is video-only: {joined}");
        assert_eq!(args.last().map(String::as_str), Some("-"));
        assert!(joined.ends_with("-f rawvideo -pix_fmt rgba -"), "{joined}");
        assert!(
            !args.contains(&"-hwaccel".to_string()),
            "a camera has no hardware decode flag: {joined}"
        );
    }

    #[test]
    fn decode_arguments_keep_the_seek_before_the_input() {
        let path = Path::new("/tmp/movie.mp4");
        let args = decode_arguments(path, 2.5, true, None, None);
        let seek = args.iter().position(|a| a == "-ss").expect("a seek flag");
        assert_eq!(args[seek + 1], "2.5");
        let input = args.iter().position(|a| a == "-i").expect("an input flag");
        assert!(seek < input, "-ss must precede its input");
        // With no seek, the flag is absent, exactly as the old list was.
        assert!(!decode_arguments(path, 0.0, false, None, None).contains(&"-ss".to_string()));
    }
}
