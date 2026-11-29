//! Integration test for the opt-in GStreamer source.
//!
//! Runs only with `--features gst`. It builds a tiny H.264 MP4 with ffmpeg,
//! probes it, decodes it through `GstSource`, and checks the frame contract.
//! A machine without ffmpeg or the required GStreamer elements skips the test
//! with a message instead of failing: the seam is optional, and the default
//! build never compiles this file.

#![cfg(feature = "gst")]

use std::path::PathBuf;
use std::process::{Command, Stdio};

use jawn_video::{GstSource, Source};

/// Run `program -version` (or an equivalent cheap probe) and report success.
fn command_available(program: &str) -> bool {
    Command::new(program)
        .arg("-version")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

/// `gst-inspect-1.0 --exists` succeeds when an element is installed.
fn element_available(element: &str) -> bool {
    Command::new("gst-inspect-1.0")
        .arg("--exists")
        .arg(element)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

/// True when `gst-inspect-1.0` is installed.
fn gst_inspect_available() -> bool {
    Command::new("gst-inspect-1.0")
        .arg("--version")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

/// True when some H.264 decoder is installed.
fn h264_decoder_available() -> bool {
    ["avdec_h264", "openh264dec", "vah264dec", "vaapih264dec"]
        .iter()
        .any(|element| element_available(element))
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
            "jawn-video-gst-{label}-{}-{nanos}",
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

#[test]
fn probe_and_decode_a_tiny_mp4_when_gstreamer_is_installed() {
    if !command_available("ffmpeg") {
        eprintln!("skipping: ffmpeg is not on PATH");
        return;
    }
    if !gst_inspect_available() {
        eprintln!("skipping: gst-inspect-1.0 is not on PATH");
        return;
    }
    for element in ["decodebin", "videoconvert", "appsink"] {
        if !element_available(element) {
            eprintln!("skipping: GStreamer element {element} is not installed");
            return;
        }
    }
    if !h264_decoder_available() {
        eprintln!("skipping: no GStreamer H.264 decoder is installed");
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
    if !status.success() {
        eprintln!("skipping: ffmpeg could not build the mp4 fixture");
        return;
    }

    let info = GstSource::probe(&clip).expect("probe the fixture");
    assert_eq!(info.width, 4);
    assert_eq!(info.height, 4);
    assert!(info.frame_count.is_none());
    assert!(
        (info.fps.as_f64() - 2.0).abs() < 1e-6,
        "unexpected rate {:?}",
        info.fps
    );

    let mut source =
        GstSource::new(clip.as_path(), info.width, info.height, info.fps).expect("build the source");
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
    assert!(count >= 1, "no frames decoded from {}", clip.display());
}
