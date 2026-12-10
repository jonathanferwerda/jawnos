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

use jawn_video::{FrameRate, GstSource, Source};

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

/// True when this machine can build and decode the tiny MP4 fixture. A false
/// result has already printed the skip reason.
fn gst_fixture_available() -> bool {
    if !command_available("ffmpeg") {
        eprintln!("skipping: ffmpeg is not on PATH");
        return false;
    }
    if !gst_inspect_available() {
        eprintln!("skipping: gst-inspect-1.0 is not on PATH");
        return false;
    }
    for element in ["decodebin", "videoconvert", "appsink"] {
        if !element_available(element) {
            eprintln!("skipping: GStreamer element {element} is not installed");
            return false;
        }
    }
    if !h264_decoder_available() {
        eprintln!("skipping: no GStreamer H.264 decoder is installed");
        return false;
    }
    true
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

/// Build a `duration_secs`-second, 2 fps, 4x4 H.264 MP4 in `dir`, or `None`
/// when ffmpeg cannot (the caller then skips, as the fixture is optional).
fn build_tiny_mp4(dir: &TempDir, duration_secs: u32) -> Option<PathBuf> {
    let clip = dir.path.join(format!("clip-{duration_secs}s.mp4"));
    let source = format!("testsrc=size=4x4:rate=2:duration={duration_secs}");
    let status = Command::new("ffmpeg")
        .args(["-y", "-f", "lavfi", "-i", &source, "-pix_fmt", "yuv420p"])
        .arg(&clip)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .expect("run ffmpeg to build the mp4 fixture");
    if !status.success() {
        eprintln!("skipping: ffmpeg could not build the mp4 fixture");
        return None;
    }
    Some(clip)
}

#[test]
fn probe_and_decode_a_tiny_mp4_when_gstreamer_is_installed() {
    if !gst_fixture_available() {
        return;
    }

    let dir = TempDir::new("mp4");
    let Some(clip) = build_tiny_mp4(&dir, 1) else {
        return;
    };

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

#[test]
fn frames_carry_the_buffer_pts_not_an_index_derived_one() {
    if !gst_fixture_available() {
        return;
    }

    let dir = TempDir::new("pts");
    let Some(clip) = build_tiny_mp4(&dir, 2) else {
        return;
    };

    let info = GstSource::probe(&clip).expect("probe the fixture");
    // Build the source at a deliberately wrong rate (30 fps for a 2 fps
    // file): an index-derived `pts` would step ~33 ms per frame, while the
    // buffers carry the file's real ~500 ms steps.
    let mut source =
        GstSource::new(clip.as_path(), info.width, info.height, FrameRate::hz(30))
            .expect("build the source");
    let mut pts = Vec::new();
    while let Some(frame) = source.next_frame().expect("decode a frame") {
        pts.push(frame.pts());
    }
    assert!(pts.len() >= 3, "expected several frames, got {pts:?}");
    // No assertion on the absolute start: this MP4's buffers start at a
    // nonzero offset on this ffmpeg build. The step alone distinguishes
    // buffer timestamps (~500 ms) from the 30 fps index synthesis (~33 ms)
    // the wrong rate above would have produced.
    for step in pts.windows(2) {
        let delta = step[1] - step[0];
        assert!(
            (400_000_000..=600_000_000).contains(&delta),
            "buffer pts should step ~500 ms at 2 fps, got step {delta} ns in {pts:?}"
        );
    }
}

#[test]
fn a_seek_discards_the_frames_before_the_target() {
    if !gst_fixture_available() {
        return;
    }

    let dir = TempDir::new("seek");
    let Some(clip) = build_tiny_mp4(&dir, 2) else {
        return;
    };

    let info = GstSource::probe(&clip).expect("probe the fixture");
    let mut source =
        GstSource::new(clip.as_path(), info.width, info.height, info.fps).expect("build the source");

    // Pull one frame first to learn the stream's base timestamp, which this
    // MP4 offsets from zero. All targets below are relative to it. (A seek
    // before any pull is covered separately by
    // `a_seek_immediately_after_construction_works_before_any_pull`.)
    let base = source
        .next_frame()
        .expect("decode the first frame")
        .expect("the first frame")
        .pts();

    // Seek one frame step past the base. `KEY_UNIT` lands on the keyframe at
    // the base, so that frame must be discarded and the first frame returned
    // must be the first at or after the target (the frame exactly at the
    // target, within one 2 fps step).
    let target = base + 500_000_000;
    source.seek_to(target).expect("seek one step forward");
    let first = source
        .next_frame()
        .expect("decode after the seek")
        .expect("a frame at or after the seek target");
    assert!(
        first.pts() >= target,
        "first frame after a seek to {target} ns must not precede the target, got {} ns",
        first.pts()
    );
    assert!(
        first.pts() < target + 500_000_000,
        "first frame after a seek to {target} ns should be within one frame step, got {} ns",
        first.pts()
    );
    let second = source
        .next_frame()
        .expect("decode the frame after the seek landing")
        .expect("the frame after the seek landing");
    assert!(
        second.pts() > first.pts(),
        "frames after a seek keep advancing: {} then {} ns",
        first.pts(),
        second.pts()
    );

    // A seek past the end reaches EOS while still discarding: clean end.
    source
        .seek_to(base + 10_000_000_000)
        .expect("seek past the end");
    assert!(
        source.next_frame().expect("decode past the end").is_none(),
        "seeking past the end should end cleanly, not hand back a pre-target frame"
    );
}

#[test]
fn a_seek_immediately_after_construction_works_before_any_pull() {
    if !gst_fixture_available() {
        return;
    }

    let dir = TempDir::new("seek-first");
    let Some(clip) = build_tiny_mp4(&dir, 2) else {
        return;
    };

    let info = GstSource::probe(&clip).expect("probe the fixture");

    // Learn this fixture's start offset from a separate sequential source:
    // its buffers may not start at zero on this ffmpeg/GStreamer build, and
    // the tolerance below is quoted against that base, exactly as in
    // `a_seek_discards_the_frames_before_the_target`. The source under test
    // must not pull a frame before it seeks.
    let base = {
        let mut probe_source =
            GstSource::new(clip.as_path(), info.width, info.height, info.fps)
                .expect("build the probe source");
        probe_source
            .next_frame()
            .expect("decode the first frame")
            .expect("the first frame")
            .pts()
    };

    let mut source =
        GstSource::new(clip.as_path(), info.width, info.height, info.fps).expect("build the source");
    // No `next_frame` has been pulled on this source yet: a seek straight
    // after construction (before any pull/preroll) must succeed.
    let target: i64 = 1_000_000_000;
    source
        .seek_to(target)
        .expect("seek to 1s immediately after construction, before any pull");
    let first = source
        .next_frame()
        .expect("decode after the seek-first seek")
        .expect("a frame at or after the seek target");
    assert!(
        first.pts() >= target,
        "first frame after a seek to {target} ns must not precede the target, got {} ns",
        first.pts()
    );
    // Within one 2 fps step of the target, plus the fixture's own start
    // offset (`base`), which shifts every buffer timestamp.
    assert!(
        first.pts() < target + 500_000_000 + base,
        "first frame after a seek to {target} ns should land within one step (plus the {base} ns start offset), got {} ns",
        first.pts()
    );
}
