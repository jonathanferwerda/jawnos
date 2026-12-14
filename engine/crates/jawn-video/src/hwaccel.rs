//! Hardware acceleration: which video encoder the live stream should use.
//!
//! The house machines range from an Intel laptop with integrated graphics to an
//! i5-6500 whose HD 530 offers VA-API and Quick Sync, and a box with no
//! `/dev/dri` at all. ffmpeg on those boxes may carry `h264_vaapi`,
//! `h264_qsv` and `h264_nvenc`, but compiled-in support is not the same as a
//! usable device, so the choice here is a *probe*, never a guess: a hardware
//! encoder is selected only when its device exists, ffmpeg lists the API, and a
//! one-frame test encode actually succeeds.
//!
//! The result is cached process-wide (`OnceLock`), so the probe runs at most
//! once and only when a stream sink first asks. Every failure, from a missing
//! device node to a probe that times out, falls back to software: acceleration
//! is a quality and headroom improvement, not a gate (`docs/video-engine.md`
//! §3.2). `JAWN_VIDEO_HWACCEL` overrides the whole decision for an operator who
//! knows the box better than the probe does.
//!
//! The decision is split into a pure [`choose`] over an override and a
//! `supported` predicate, so the table is testable without a GPU or ffmpeg; the
//! impure [`detect`] only supplies the real predicate and the cached answer.

use std::io::Write;
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

use crate::sink::h264_encoder_options;
use crate::source::FrameRate;

/// The H.264 encoder the live stream sink will use.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HwEncoder {
    /// `libx264`: always available, the fallback on every machine.
    Software,
    /// `h264_vaapi`: Intel/AMD integrated graphics through `/dev/dri`.
    Vaapi,
    /// `h264_qsv`: Intel Quick Sync through the same render node.
    Qsv,
    /// `h264_nvenc`: NVIDIA through the proprietary driver's device nodes.
    Nvenc,
}

impl HwEncoder {
    /// True for a real hardware encoder, false for the software fallback.
    /// A failed hardware stream is the only thing worth latching off.
    pub const fn is_hardware(self) -> bool {
        !matches!(self, HwEncoder::Software)
    }

    /// The name the status line and the startup log report.
    pub const fn name(self) -> &'static str {
        match self {
            HwEncoder::Software => "software",
            HwEncoder::Vaapi => "vaapi",
            HwEncoder::Qsv => "qsv",
            HwEncoder::Nvenc => "nvenc",
        }
    }
}

/// The environment variable that overrides detection.
pub const HWACCEL_ENV: &str = "JAWN_VIDEO_HWACCEL";

/// The DRM render node VA-API and QSV both upload to.
const RENDER_NODE: &str = "/dev/dri/renderD128";

/// How long one encode probe may run before it is treated as "no hardware".
///
/// The probe is one 128x72 frame; a working device answers in well under a
/// second. The bound exists so a wedged driver cannot stall the first stream
/// frame indefinitely.
const PROBE_TIMEOUT: Duration = Duration::from_secs(3);

/// The synthetic source the probe encodes: one frame, tiny, no file. Thirty
/// frames a second so the probe's `-g` is the same quarter-second GOP a live
/// stream at 30 fps uses.
const PROBE_INPUT: &str = "testsrc=size=128x72:rate=30";

/// The probe picture size, below the stream ceiling and even on both sides, so
/// the probe runs the same no-scale filter chain a small live frame does.
const PROBE_WIDTH: u32 = 128;
const PROBE_HEIGHT: u32 = 72;

/// The rate the probe's GOP is derived from, matching a live 30 fps stream.
const PROBE_FPS: FrameRate = FrameRate::hz(30);

/// The operator's override, parsed from [`HWACCEL_ENV`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Override {
    /// Probe and pick the best available hardware, else software.
    Auto,
    /// Never use hardware.
    None,
    /// Require VA-API, else software.
    Vaapi,
    /// Require QSV, else software.
    Qsv,
    /// Require NVENC, else software.
    Nvenc,
}

impl Override {
    /// The wire word this override answers to, for the test table.
    #[cfg(test)]
    fn as_str(self) -> &'static str {
        match self {
            Override::Auto => "auto",
            Override::None => "none",
            Override::Vaapi => "vaapi",
            Override::Qsv => "qsv",
            Override::Nvenc => "nvenc",
        }
    }
}

/// Parse the override word, defaulting to `auto`.
///
/// An unset or empty value, and any word we do not recognise, mean `auto`: the
/// probe still protects a typo from selecting a broken encoder. Matching is
/// case-insensitive so `VAAPI` from a shell profile works.
fn parse_override(value: Option<&str>) -> Override {
    let Some(value) = value else {
        return Override::Auto;
    };
    match value.trim().to_ascii_lowercase().as_str() {
        "none" => Override::None,
        "vaapi" => Override::Vaapi,
        "qsv" => Override::Qsv,
        "nvenc" => Override::Nvenc,
        _ => Override::Auto,
    }
}

/// Run the override past a capability predicate and pick one encoder.
///
/// Pure so [`tests`] can pin the whole decision table. Even an explicit override
/// must pass `supported`, so `vaapi` on a box with no render node is software,
/// not a stream that fails on its first frame.
fn choose(requested: Override, mut supported: impl FnMut(HwEncoder) -> bool) -> HwEncoder {
    match requested {
        Override::None => HwEncoder::Software,
        Override::Vaapi => pick(HwEncoder::Vaapi, &mut supported),
        Override::Qsv => pick(HwEncoder::Qsv, &mut supported),
        Override::Nvenc => pick(HwEncoder::Nvenc, &mut supported),
        // Integrated Intel first (the house laptop and table box), then NVIDIA.
        // VA-API and QSV share the render node on Intel, so VA-API is tried
        // before QSV; a machine with neither still reaches NVENC.
        Override::Auto => [HwEncoder::Vaapi, HwEncoder::Qsv, HwEncoder::Nvenc]
            .into_iter()
            .find(|candidate| supported(*candidate))
            .unwrap_or(HwEncoder::Software),
    }
}

/// One explicit encoder if it is supported, else software.
fn pick(encoder: HwEncoder, supported: &mut impl FnMut(HwEncoder) -> bool) -> HwEncoder {
    if supported(encoder) {
        encoder
    } else {
        HwEncoder::Software
    }
}

/// Set once a hardware encoder fails at runtime, after the probe passed.
///
/// The probe cannot see every driver that rejects an option at encode time, so
/// a mid-stream failure must degrade the whole process, not just the stream
/// that hit it. `selected_encoder` consults this on every call, so once set the
/// rest of the process stays on software even though the probe answer is
/// cached positively.
static HARDWARE_FAILED: AtomicBool = AtomicBool::new(false);

/// Record that a hardware encoder failed at runtime: spawn refused or the
/// encoder's write pipe broke. Called by the stream sink; crate-visible only.
pub(crate) fn note_hardware_failure() {
    HARDWARE_FAILED.store(true, Ordering::SeqCst);
}

/// Whether a hardware encoder has failed at runtime in this process.
fn hardware_failed() -> bool {
    HARDWARE_FAILED.load(Ordering::SeqCst)
}

/// Clear the latch. Tests only, so one test cannot poison another.
#[cfg(test)]
fn reset_hardware_failure() {
    HARDWARE_FAILED.store(false, Ordering::SeqCst);
}

/// Combine a cached probe answer with the runtime latch.
///
/// Pure so the recovery rule is testable without a GPU: a latched failure wins
/// over even a positive hardware probe, and leaves a software selection alone.
fn selected_from(probe: HwEncoder, failed: bool) -> HwEncoder {
    if failed {
        HwEncoder::Software
    } else {
        probe
    }
}

/// The cached probe answer, written at most once per process.
///
/// Kept at module scope so [`current`] can read it without running the probe.
static SELECTED: OnceLock<HwEncoder> = OnceLock::new();

/// The encoder this process should use, probing once and caching the answer.
///
/// The probe result is cached in the `OnceLock`; the runtime failure latch is
/// re-read on every call, so a hardware failure after the probe still returns
/// [`HwEncoder::Software`]. The first call writes exactly one stderr line naming
/// the probe result, so the supervisor log says whether hardware engaged.
pub fn selected_encoder() -> HwEncoder {
    let probe = *SELECTED.get_or_init(|| {
        let encoder = detect();
        // Best effort, never a panic. The engine's stderr is often a pty which a
        // dead supervisor leaves as a deleted device; `eprintln!` panics on that
        // write fault, and a panic inside this initializer poisons the
        // process-wide `OnceLock`, so every later `start` dies before its worker
        // runs with no frame and no error (the laptop, 2026-12-14).
        let _ = announce_selection(encoder, &mut std::io::stderr());
        encoder
    });
    selected_from(probe, hardware_failed())
}

/// Write the one startup line that names the probed encoder. It returns the
/// write's error rather than panicking, so a dead stderr cannot poison the
/// selection's `OnceLock`.
fn announce_selection(encoder: HwEncoder, out: &mut impl Write) -> std::io::Result<()> {
    writeln!(out, "jawn-video: hwaccel={}", encoder.name())
}

/// The cached probe answer, without running a probe.
///
/// `None` until [`selected_encoder`] has been called at least once. The runtime
/// failure latch is applied, so the name is the encoder actually in use.
/// Callers that poll (the `status` action) must use this, never
/// [`selected_encoder`].
#[cfg_attr(not(feature = "serve"), allow(dead_code))]
pub fn current() -> Option<HwEncoder> {
    SELECTED
        .get()
        .map(|probe| selected_from(*probe, hardware_failed()))
}

/// True when the file decoder may ask ffmpeg for `-hwaccel auto`.
///
/// Unlike the encoder choice this is not probed: `-hwaccel auto` is safe on a
/// machine with no hardware (ffmpeg silently uses software), so it is only
/// turned off when the operator says `none`. This keeps the decode path free of
/// the probe's startup cost on every seek.
pub fn decode_enabled() -> bool {
    parse_override(std::env::var(HWACCEL_ENV).ok().as_deref()) != Override::None
}

/// The render node the VA-API encoder uploads to.
pub fn vaapi_device() -> &'static str {
    RENDER_NODE
}

/// Read the environment and run the real probe.
fn detect() -> HwEncoder {
    let override_value = std::env::var(HWACCEL_ENV).ok();
    choose(parse_override(override_value.as_deref()), supports)
}

/// Whether one encoder actually works on this machine right now.
fn supports(encoder: HwEncoder) -> bool {
    match encoder {
        HwEncoder::Software => true,
        // VA-API and QSV both need the DRM render node and the matching API in
        // ffmpeg's build before the encode probe is worth the fork.
        HwEncoder::Vaapi => {
            Path::new(RENDER_NODE).exists() && hwaccels_contain("vaapi") && probe(encoder)
        }
        HwEncoder::Qsv => {
            Path::new(RENDER_NODE).exists() && hwaccels_contain("qsv") && probe(encoder)
        }
        // NVENC is not a DRM render node; it appears as `cuda` in `-hwaccels`
        // and as a character device once the driver is loaded.
        HwEncoder::Nvenc => nvidia_device_present() && hwaccels_contain("cuda") && probe(encoder),
    }
}

/// True when `/dev/nvidia0` or `/dev/nvidiactl` exists.
fn nvidia_device_present() -> bool {
    Path::new("/dev/nvidia0").exists() || Path::new("/dev/nvidiactl").exists()
}

/// Whether `ffmpeg -hwaccels` lists `api` (lowercase, e.g. `vaapi`).
///
/// This is a build-capability check, not a device check: a box can compile
/// `vaapi` in and have no render node. `-hwaccels` exits at once, so no timeout
/// is needed here.
fn hwaccels_contain(api: &str) -> bool {
    let output = Command::new("ffmpeg")
        .args(["-hide_banner", "-hwaccels"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output();
    match output {
        Ok(output) => String::from_utf8_lossy(&output.stdout)
            .to_ascii_lowercase()
            .contains(api),
        Err(_) => false,
    }
}

/// Build the one-frame encode probe for `encoder`.
///
/// The probe reuses [`h264_encoder_options`], the *same* builder the live
/// stream calls, against a null output. A driver or build that rejects any of
/// the live filter, codec or rate options therefore fails the probe here and
/// the machine stays on `libx264`, instead of failing on the first live frame.
fn probe_command(encoder: HwEncoder) -> Command {
    let (_, gop) = crate::sink::stream_rate(PROBE_FPS);
    let gop = gop.to_string();
    let mut command = Command::new("ffmpeg");
    command.args([
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-f",
        "lavfi",
        "-i",
        PROBE_INPUT,
        "-frames:v",
        "1",
    ]);
    command.args(h264_encoder_options(
        encoder,
        PROBE_WIDTH,
        PROBE_HEIGHT,
        PROBE_FPS,
        &gop,
        crate::sink::DEFAULT_STREAM_MAX_HEIGHT,
    ));
    command.args(["-f", "null", "-"]);
    command
}

/// Run the probe with a bounded wait; any failure, including a timeout, is
/// "this encoder does not work here".
fn probe(encoder: HwEncoder) -> bool {
    let mut command = probe_command(encoder);
    command
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    let mut child = match command.spawn() {
        Ok(child) => child,
        Err(_) => return false,
    };
    let deadline = Instant::now() + PROBE_TIMEOUT;
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return status.success(),
            Ok(None) => {}
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return false;
            }
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return false;
        }
        std::thread::sleep(Duration::from_millis(10));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_override_reads_every_word_and_defaults_to_auto() {
        assert_eq!(parse_override(None), Override::Auto);
        assert_eq!(parse_override(Some("")), Override::Auto);
        assert_eq!(parse_override(Some("auto")), Override::Auto);
        assert_eq!(parse_override(Some("none")), Override::None);
        assert_eq!(parse_override(Some("vaapi")), Override::Vaapi);
        assert_eq!(parse_override(Some("QSV")), Override::Qsv);
        assert_eq!(parse_override(Some(" nvenc ")), Override::Nvenc);
        assert_eq!(
            parse_override(Some("cuda")),
            Override::Auto,
            "an unknown word still goes through the probe"
        );
    }

    #[test]
    fn choose_prefers_vaapi_then_qsv_then_nvenc_in_auto() {
        // No hardware at all: software.
        assert_eq!(choose(Override::Auto, |_| false), HwEncoder::Software);
        // Only NVIDIA: auto reaches it after the Intel candidates fail.
        assert_eq!(
            choose(Override::Auto, |encoder| encoder == HwEncoder::Nvenc),
            HwEncoder::Nvenc
        );
        // Intel integrated usually answers to VA-API, which auto tries first.
        assert_eq!(
            choose(Override::Auto, |encoder| {
                matches!(encoder, HwEncoder::Vaapi | HwEncoder::Qsv)
            }),
            HwEncoder::Vaapi
        );
        assert_eq!(
            choose(Override::Auto, |encoder| encoder == HwEncoder::Qsv),
            HwEncoder::Qsv
        );
    }

    #[test]
    fn choose_never_returns_unsupported_hardware() {
        // `none` ignores even a working device.
        assert_eq!(choose(Override::None, |_| true), HwEncoder::Software);
        // An explicit encoder that fails its probe degrades to software rather
        // than to a different API.
        assert_eq!(choose(Override::Vaapi, |_| false), HwEncoder::Software);
        assert_eq!(choose(Override::Qsv, |_| false), HwEncoder::Software);
        assert_eq!(choose(Override::Nvenc, |_| false), HwEncoder::Software);
        // And a working explicit encoder is kept as itself.
        assert_eq!(
            choose(Override::Nvenc, |encoder| encoder == HwEncoder::Nvenc),
            HwEncoder::Nvenc
        );
    }

    #[test]
    fn the_override_word_round_trips() {
        for word in ["auto", "none", "vaapi", "qsv", "nvenc"] {
            assert_eq!(parse_override(Some(word)).as_str(), word);
        }
    }

    #[test]
    fn only_the_software_encoder_is_not_hardware() {
        assert!(!HwEncoder::Software.is_hardware());
        assert!(HwEncoder::Vaapi.is_hardware());
        assert!(HwEncoder::Qsv.is_hardware());
        assert!(HwEncoder::Nvenc.is_hardware());
    }

    #[test]
    fn every_encoder_has_the_name_the_status_line_reports() {
        for (encoder, name) in [
            (HwEncoder::Software, "software"),
            (HwEncoder::Vaapi, "vaapi"),
            (HwEncoder::Qsv, "qsv"),
            (HwEncoder::Nvenc, "nvenc"),
        ] {
            assert_eq!(encoder.name(), name);
        }
    }

    #[test]
    fn the_probe_runs_the_same_h264_options_as_the_live_stream() {
        let (_, gop) = crate::sink::stream_rate(PROBE_FPS);
        let gop = gop.to_string();
        for encoder in [
            HwEncoder::Software,
            HwEncoder::Vaapi,
            HwEncoder::Qsv,
            HwEncoder::Nvenc,
        ] {
            let live_options = h264_encoder_options(
                encoder,
                PROBE_WIDTH,
                PROBE_HEIGHT,
                PROBE_FPS,
                &gop,
                crate::sink::DEFAULT_STREAM_MAX_HEIGHT,
            );

            // The live stream embeds exactly this option run, so a probe that
            // passes is proving the real list, not an approximation.
            let live = crate::sink::stream_arguments_with_encoder(
                crate::sink::StreamFormat::Fmp4,
                PROBE_WIDTH,
                PROBE_HEIGHT,
                PROBE_FPS,
                None,
                encoder,
                crate::sink::DEFAULT_STREAM_MAX_HEIGHT,
            )
            .expect("live arguments");
            assert!(
                live.windows(live_options.len())
                    .any(|window| window == live_options.as_slice()),
                "the live {encoder:?} stream does not carry the shared options"
            );

            // The probe carries the same run verbatim, then a null output.
            let probe: Vec<String> = probe_command(encoder)
                .get_args()
                .map(|arg| arg.to_string_lossy().into_owned())
                .collect();
            let start = probe
                .iter()
                .position(|arg| arg == "-frames:v")
                .expect("the probe's frame bound")
                + 2;
            assert_eq!(
                &probe[start..start + live_options.len()],
                live_options.as_slice(),
                "the {encoder:?} probe does not reuse the live options"
            );
            assert_eq!(
                probe[start + live_options.len()..].to_vec(),
                vec!["-f".to_string(), "null".to_string(), "-".to_string()],
                "the probe ends on a null output"
            );

            // The shared GOP and bitrate window are in every encoder's run.
            for flag in ["-g", "-maxrate", "5M", "-bufsize", "10M"] {
                assert!(
                    live_options.iter().any(|arg| arg == flag),
                    "{encoder:?} misses the shared {flag}"
                );
            }
        }
    }

    #[test]
    fn the_startup_diagnostic_names_the_selected_encoder() {
        let mut out = Vec::new();
        announce_selection(HwEncoder::Vaapi, &mut out).expect("an in-memory write");
        assert_eq!(
            String::from_utf8(out).expect("utf8"),
            "jawn-video: hwaccel=vaapi\n"
        );
    }

    #[test]
    fn a_dead_stderr_is_an_error_and_never_a_panic() {
        struct DeadStderr;
        impl Write for DeadStderr {
            fn write(&mut self, _buf: &[u8]) -> std::io::Result<usize> {
                Err(std::io::Error::from(std::io::ErrorKind::BrokenPipe))
            }
            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        assert!(
            announce_selection(HwEncoder::Software, &mut DeadStderr).is_err(),
            "a failed write is returned, not a panic that poisons the selection"
        );
    }

    #[test]
    fn a_latched_failure_forces_software_even_after_a_positive_probe() {
        // Pure decision: a cached positive hardware probe is overridden by the
        // runtime latch.
        assert_eq!(selected_from(HwEncoder::Vaapi, true), HwEncoder::Software);
        assert_eq!(selected_from(HwEncoder::Qsv, true), HwEncoder::Software);
        assert_eq!(selected_from(HwEncoder::Nvenc, true), HwEncoder::Software);
        assert_eq!(selected_from(HwEncoder::Vaapi, false), HwEncoder::Vaapi);

        // And the public entry point reads the process latch on every call.
        reset_hardware_failure();
        assert!(!hardware_failed());
        note_hardware_failure();
        assert!(hardware_failed());
        assert_eq!(
            selected_encoder(),
            HwEncoder::Software,
            "a runtime hardware failure wins over a cached probe"
        );
        reset_hardware_failure();
        assert!(!hardware_failed());
    }

    #[test]
    fn a_software_selection_is_unaffected_by_the_latch() {
        assert_eq!(
            selected_from(HwEncoder::Software, false),
            HwEncoder::Software
        );
        assert_eq!(
            selected_from(HwEncoder::Software, true),
            HwEncoder::Software,
            "a latched failure leaves an already-software selection alone"
        );
    }
}
