//! Desktop capture in, virtual camera out: the screen source and the
//! v4l2 sink that let an engine without `getDisplayMedia` share the screen.
//!
//! [`GrimScreenSource`] captures through `grim` (wlr-screencopy) as a
//! subprocess per frame -- the same shape the audio engine's system capture
//! uses for `parec` (`engine/src/system_capture.rs`): a missing tool is a
//! dropout with a named cause, never a wedged callback. It deliberately
//! needs no portal handshake and no new crate: on the Sway session this
//! desktop runs, screencopy is the system capture path. A PipeWire/portal
//! backend behind the `gst` feature can replace the body later without
//! changing the trait surface or the sink.
//!
//! [`V4l2Sink`] writes RGBA frames to a `v4l2loopback` device through one
//! managed `ffmpeg` child, the BroadcastSink pattern, so a page's ordinary
//! `getUserMedia` sees a camera labelled "JawnOS Screen". The device is
//! created and owned outside the engine (the module, loaded by the image
//! or the person); a missing device is refused before ffmpeg is spawned.

use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use crate::sink::{Sink, SinkError};
use crate::source::{FrameRate, Source, SourceError, SourceInfo};
use crate::{Frame, PixelFormat};

/// How a screen source paces itself when the capture tool is slower than
/// the requested rate: the next frame waits out the interval instead of
/// bursting, so `pts` stays honest at the configured fps.
fn interval_of(fps: FrameRate) -> Duration {
    Duration::from_nanos(
        (u64::from(fps.denominator) * 1_000_000_000) / u64::from(fps.numerator.max(1)),
    )
}

/// Parse a P6 PPM into packed RGBA. `maxval` must be 255: grim writes 8-bit
/// samples, and silently scaling a 16-bit stream would corrupt the picture.
fn parse_ppm(bytes: &[u8]) -> Result<(u32, u32, Vec<u8>), String> {
    let mut index = 0usize;
    let token = |index: &mut usize| -> Result<String, String> {
        // Skip whitespace and #-to-end-of-line comments, grim-style.
        loop {
            while *index < bytes.len() && bytes[*index].is_ascii_whitespace() {
                *index += 1;
            }
            if *index < bytes.len() && bytes[*index] == b'#' {
                while *index < bytes.len() && bytes[*index] != b'\n' {
                    *index += 1;
                }
                continue;
            }
            break;
        }
        let start = *index;
        while *index < bytes.len() && !bytes[*index].is_ascii_whitespace() {
            *index += 1;
        }
        if start == *index {
            return Err("truncated PPM header".to_string());
        }
        String::from_utf8(bytes[start..*index].to_vec())
            .map_err(|_| "PPM header is not text".to_string())
    };
    if token(&mut index)? != "P6" {
        return Err("not a P6 PPM".to_string());
    }
    let width: u32 = token(&mut index)?.parse().map_err(|_| "bad PPM width".to_string())?;
    let height: u32 = token(&mut index)?.parse().map_err(|_| "bad PPM height".to_string())?;
    let maxval: u32 = token(&mut index)?.parse().map_err(|_| "bad PPM maxval".to_string())?;
    if maxval != 255 {
        return Err(format!("unsupported PPM maxval {maxval} (want 255)"));
    }
    // Exactly one whitespace byte separates the header from the raster.
    if index < bytes.len() && bytes[index].is_ascii_whitespace() {
        index += 1;
    }
    let pixels = (width as usize)
        .checked_mul(height as usize)
        .ok_or("PPM dimensions overflow".to_string())?;
    let need = pixels.checked_mul(3).ok_or("PPM dimensions overflow".to_string())?;
    if bytes.len() - index < need {
        return Err("truncated PPM raster".to_string());
    }
    let mut rgba = Vec::with_capacity(pixels * 4);
    for px in bytes[index..index + need].chunks_exact(3) {
        rgba.extend_from_slice(px);
        rgba.push(255);
    }
    Ok((width, height, rgba))
}

/// The desktop, one `grim` still at a time, paced to `fps`.
///
/// Each frame is a fresh subprocess, so the achievable rate is whatever
/// grim sustains (a still every 30-100 ms on this class of machine); the
/// requested fps is a ceiling and a pacing contract for `pts`, not a
/// promise. `region` is passed to `grim -g` verbatim ("WxH+X+Y" or a
/// slurp selection); `None` captures the whole output.
#[derive(Clone, Debug)]
pub struct GrimScreenSource {
    fps: FrameRate,
    region: Option<String>,
    program: PathBuf,
    info: Option<SourceInfo>,
    index: u64,
    last: Option<Instant>,
}

impl GrimScreenSource {
    /// A whole-output source at `fps`.
    pub fn new(fps: FrameRate) -> Self {
        Self::with_region(fps, None)
    }

    /// A source over one `grim -g` region.
    pub fn with_region(fps: FrameRate, region: Option<String>) -> Self {
        Self::with_program(fps, region, PathBuf::from("grim"))
    }

    /// A source driven by `program` instead of `grim` (the test's seam:
    /// a missing program must be a named error, not a PATH gamble).
    pub fn with_program(fps: FrameRate, region: Option<String>, program: PathBuf) -> Self {
        Self {
            fps,
            region,
            program,
            info: None,
            index: 0,
            last: None,
        }
    }

    /// Capture one still. Split from `next_frame` so a test can name the
    /// exact failure a headless machine produces.
    fn capture(&self) -> Result<Vec<u8>, SourceError> {
        let mut command = Command::new(&self.program);
        if let Some(region) = &self.region {
            command.arg("-g").arg(region);
        }
        command.args(["-t", "ppm", "-"]).stdout(Stdio::piped()).stderr(Stdio::null());
        let output = command.output().map_err(|error| {
            SourceError::Io(format!("{}: {error}", self.program.display()))
        })?;
        if !output.status.success() {
            return Err(SourceError::Io(format!(
                "grim exited with {} (no Wayland screencopy?)",
                output.status
            )));
        }
        Ok(output.stdout)
    }
}

impl Source for GrimScreenSource {
    fn name(&self) -> &'static str {
        "screen"
    }

    fn next_frame(&mut self) -> Result<Option<Frame>, SourceError> {
        let interval = interval_of(self.fps);
        if let Some(last) = self.last {
            let due = last + interval;
            let now = Instant::now();
            if due > now {
                std::thread::sleep(due - now);
            }
        }
        let bytes = self.capture()?;
        self.last = Some(Instant::now());
        let (width, height, rgba) =
            parse_ppm(&bytes).map_err(SourceError::Io)?;
        let stride = (width as usize) * 4;
        let pts = (self.index as i64)
            .checked_mul(interval.as_nanos() as i64)
            .unwrap_or(i64::MAX);
        self.index += 1;
        let frame = Frame::from_rgba(width, height, stride, pts, rgba)
            .map_err(|error| SourceError::Io(format!("captured frame: {error}")))?;
        self.info = Some(SourceInfo {
            format: PixelFormat::Rgba8,
            width,
            height,
            fps: self.fps,
            frame_count: None,
        });
        Ok(Some(frame))
    }

    fn describe(&self) -> SourceInfo {
        // Before the first capture the size is genuinely unknown; the
        // 1280x720 fallback is a status-line placeholder only. Consumers
        // that open a sink from `describe` must re-read it after the
        // first frame (the screen subcommand does).
        self.info.unwrap_or(SourceInfo {
            format: PixelFormat::Rgba8,
            width: 1280,
            height: 720,
            fps: self.fps,
            frame_count: None,
        })
    }
}

/// The ffmpeg argument list for one v4l2loopback writer, kept pure so the
/// contract is testable without a device.
pub fn v4l2_arguments(
    width: u32,
    height: u32,
    fps: FrameRate,
    device: &Path,
) -> Vec<String> {
    let rate = if fps.denominator == 1 {
        fps.numerator.to_string()
    } else {
        format!("{}/{}", fps.numerator, fps.denominator)
    };
    [
        "-y",
        "-f",
        "rawvideo",
        "-vcodec",
        "rawvideo",
        "-pix_fmt",
        "rgba",
        "-s",
        &format!("{width}x{height}"),
        "-r",
        &rate,
        "-i",
        "-",
        "-vcodec",
        "rawvideo",
        "-pix_fmt",
        "yuv420p",
        "-f",
        "v4l2",
    ]
    .iter()
    .map(|s| s.to_string())
    .chain(std::iter::once(device.display().to_string()))
    .collect()
}

/// RGBA frames into a `v4l2loopback` device, as one managed ffmpeg child.
///
/// Spawned lazily on the first frame, at that frame's size; a later frame
/// of another size is refused rather than silently rescaled (the loopback
/// device's format is fixed until it is reopened, and a silent mismatch
/// tears). `finish` closes stdin and reaps the child; dropping mid-stream
/// kills it, so a crashed engine never leaves an ffmpeg writing forever.
pub struct V4l2Sink {
    device: PathBuf,
    fps: FrameRate,
    child: Option<Child>,
    stdin: Option<std::process::ChildStdin>,
    dims: Option<(u32, u32)>,
    finished: bool,
}

impl V4l2Sink {
    /// A sink for `device` at `fps`. The device must already exist.
    pub fn new(device: impl Into<PathBuf>, fps: FrameRate) -> Self {
        Self {
            device: device.into(),
            fps,
            child: None,
            stdin: None,
            dims: None,
            finished: false,
        }
    }

    /// The device path this sink owns.
    pub fn device(&self) -> &Path {
        &self.device
    }

    fn spawn(&mut self, width: u32, height: u32) -> Result<(), SinkError> {
        if !self.device.exists() {
            return Err(SinkError::Io(format!(
                "virtual camera device {} does not exist (load the v4l2loopback module first)",
                self.device.display()
            )));
        }
        let mut child = Command::new("ffmpeg")
            .args(v4l2_arguments(width, height, self.fps, &self.device))
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| SinkError::Io(format!("ffmpeg: {error}")))?;
        self.stdin = child.stdin.take();
        self.child = Some(child);
        self.dims = Some((width, height));
        Ok(())
    }
}

impl Sink for V4l2Sink {
    fn name(&self) -> &'static str {
        "v4l2"
    }

    fn write(&mut self, frame: &Frame) -> Result<(), SinkError> {
        if self.finished {
            return Err(SinkError::AlreadyFinished);
        }
        let (width, height) = (frame.width(), frame.height());
        match self.dims {
            None => self.spawn(width, height)?,
            Some(dims) if dims != (width, height) => {
                return Err(SinkError::InvalidFrame(format!(
                    "frame is {width}x{height}, device is {}x{}",
                    dims.0, dims.1
                )));
            }
            Some(_) => {}
        }
        let stdin = self
            .stdin
            .as_mut()
            .ok_or_else(|| SinkError::Record("ffmpeg stdin was taken".to_string()))?;
        let packed = (width as usize) * 4;
        if frame.stride() == packed {
            stdin
                .write_all(frame.data())
                .map_err(|error| SinkError::Record(format!("ffmpeg write: {error}")))?;
        } else {
            // Repack padded rows; the device format is packed by definition.
            let mut row = Vec::with_capacity(packed * height as usize);
            for y in 0..height as usize {
                let start = y * frame.stride();
                row.extend_from_slice(&frame.data()[start..start + packed]);
            }
            stdin
                .write_all(&row)
                .map_err(|error| SinkError::Record(format!("ffmpeg write: {error}")))?;
        }
        Ok(())
    }

    fn finish(&mut self) -> Result<(), SinkError> {
        if self.finished {
            return Ok(());
        }
        self.finished = true;
        self.stdin.take();
        if let Some(mut child) = self.child.take() {
            let _ = child.wait();
        }
        Ok(())
    }
}

impl Drop for V4l2Sink {
    fn drop(&mut self) {
        self.stdin.take();
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ppm_parses_and_packs_alpha() {
        // P6, a comment, 2x1, one white and one black pixel.
        let mut bytes = b"P6\n# grim\n2 1\n255\n".to_vec();
        bytes.extend_from_slice(&[255, 255, 255, 0, 0, 0]);
        let (w, h, rgba) = parse_ppm(&bytes).expect("parses");
        assert_eq!((w, h), (2, 1));
        assert_eq!(rgba, vec![255, 255, 255, 255, 0, 0, 0, 255]);
    }

    #[test]
    fn ppm_refuses_short_and_wide_samples() {
        assert!(parse_ppm(b"P6\n1 1\n255\n\x01\x02").is_err());
        assert!(parse_ppm(b"P6\n1 1\n65535\n\x01\x02\x03\x04\x05\x06").is_err());
        assert!(parse_ppm(b"P3\n1 1\n255\n0 0 0").is_err());
    }

    #[test]
    fn v4l2_arguments_name_the_device_and_rate() {
        let args = v4l2_arguments(1280, 720, FrameRate::hz(15), Path::new("/dev/video2"));
        assert_eq!(args.last().map(String::as_str), Some("/dev/video2"));
        assert!(args.windows(2).any(|w| w == ["-s", "1280x720"]));
        assert!(args.windows(2).any(|w| w == ["-r", "15"]));
        assert!(args.windows(2).any(|w| w == ["-f", "v4l2"]));
    }

    #[test]
    fn missing_device_is_refused_before_spawn() {
        let mut sink = V4l2Sink::new("/dev/jawnos-no-such-video-device", FrameRate::hz(15));
        let frame = Frame::new(2, 2, 0);
        let error = sink.write(&frame).expect_err("no device, no spawn");
        assert!(matches!(error, SinkError::Io(_)), "{error}");
    }

    #[test]
    fn capture_without_grim_says_so() {
        // A missing program: the error must name the tool, not panic or
        // hang. (A headless host reads the same shape from a real grim
        // that cannot reach a compositor.)
        let source = GrimScreenSource::with_program(
            FrameRate::hz(15),
            None,
            PathBuf::from("/nonexistent-jawnos-grim"),
        );
        match source.capture() {
            Err(SourceError::Io(message)) => {
                assert!(message.contains("grim"), "{message}")
            }
            other => panic!("expected a grim I/O error, got {other:?}"),
        }
    }
}
