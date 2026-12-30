//! The JSON-line control surface for the video frame graph.
//!
//! One request per line, one reply per line, one client at a time
//! (`docs/video-engine.md` §4.1, §4.5). The socket loop lives in the
//! `jawn-video` binary; this module holds the part that is worth testing on its
//! own: [`Engine`] and the pure [`handle_line`] that turns one request into one
//! reply. Keeping the parser and the worker here means the protocol has unit
//! tests without a socket, a listener or a background process.
//!
//! The engine is deliberately small. A run owns exactly one source (a worker
//! thread builds it because [`Source`] is not `Send`), one pipeline and a list
//! of sinks. The plan's inserts live behind a mutex so a live `param` can move a
//! control and the worker can rebuild only the pipeline on the next frame; a new
//! `plan` replaces the inserts and the sink list, so the worker rebuilds both.
//!
//! The frame loop follows the audio engine's master sample when a `clock`
//! command supplies one: a frame is presented at its target sample, held while
//! the master is behind, and dropped when the master has moved past it
//! (`docs/video-engine.md` §4.3). With no master sample it falls back to a
//! monotonic deadline at the plan's frame rate.

use std::collections::BTreeMap;
use std::fs;
use std::io::{Read, Write};
use std::net::{Ipv4Addr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, SyncSender};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use serde_json::{json, Map, Value};

use crate::camera::CameraHub;
use crate::camera_watch::{active_camera_mode, CameraWatch, CameraWatchConfig, CameraWatchFormat, CameraWatchStatus};
use crate::hwaccel::{self, HwEncoder};
use crate::vision::{VisionConfig, VisionStatus, VisionWorker, VISION_HAND_HOLD_MAX_MS};
use crate::mixer::{MixerFrame, ProgramMixer, Transition, TransitionKind};
use crate::plan::{PlanProblem, PlanRepair};
use crate::publish::{PublishCatalog, PublishConfig, PublishHub};
use crate::sink::{
    BroadcastFormat, BroadcastProfile, BroadcastSink, PngFileSink, PreviewSink, RecordSink, Sink,
    StreamFormat, StreamSink, DEFAULT_STREAM_MAX_HEIGHT,
};
use crate::source::{FrameRate, Source, SourceError, SourceInfo, TestPatternSource};
#[cfg(feature = "gst")]
use crate::GstSource;
use crate::{
    pts_ns_to_samples, record_codec_for_path, samples_to_pts_ns, BlendMode, FfmpegSource, Frame,
    FrameContext, GeometryOp, GeometryPlan, Insert, Overlay, RecordConfig, RetimedSource,
    ScaleMode, TimeMode, TimePlan, TimelineOp, TimelinePlan, TimelineStage, VideoPlan,
    WipeDirection, DEFAULT_RECORD_CRF, MAX_RECORD_CRF,
};

/// Samples per second in the master clock when a `clock` command omits `rate`.
const DEFAULT_MASTER_RATE: u32 = 48_000;

/// A `switch` with a fade or wipe but no duration is half a second.
const DEFAULT_SWITCH_MS: u32 = 500;

/// Cap a transition so a typo cannot keep the program blending for days.
const MAX_SWITCH_FRAMES: u64 = 1_000_000;

/// How many times a failing decoder is rebuilt before the worker gives up.
///
/// A source error stops the worker only after these attempts: the preview, the
/// sinks and a running recording survive a recoverable restart.
const MAX_DECODER_RESTARTS: u32 = 3;

/// How long to pause between decoder rebuilds, so a file that fails instantly
/// cannot spin the loop.
const DECODER_RESTART_PAUSE_MS: u64 = 50;

/// How long `stop` waits for the worker to join before giving up for now.
///
/// Under the Perl clients' 5s reply timeout: a wedged worker must not wedge
/// the single-threaded control loop with it. On timeout the handle goes back
/// and a later `stop` retries.
const STOP_JOIN_TIMEOUT: Duration = Duration::from_secs(4);

/// How often `stop` re-checks a joining worker.
const STOP_POLL_INTERVAL: Duration = Duration::from_millis(10);

/// A switch request the control thread hands to the worker.
#[derive(Clone, Debug)]
struct SwitchRequest {
    /// The source to build in the worker thread.
    source: SourceSpec,
    /// How to reach it.
    transition: SwitchTransition,
    /// Hold the source and cut to it when the current program ends, instead of
    /// applying it on the next frame. An episode list uses this so the output
    /// timeline never breaks.
    at_end: bool,
}

/// A parsed `transition` object, before the program's frame rate is known.
#[derive(Clone, Debug)]
struct SwitchTransition {
    /// Cut, fade or wipe.
    kind: TransitionKind,
    /// Preferred length in milliseconds.
    duration_ms: Option<u32>,
    /// Alternative length in output frames.
    duration_frames: Option<u32>,
    /// Wipe edge direction.
    direction: WipeDirection,
    /// Wipe edge softness in pixels.
    feather: u32,
    /// The math mode a `blend` transition uses.
    mode: BlendMode,
}

impl SwitchTransition {
    /// The immediate transition.
    fn cut() -> Self {
        Self {
            kind: TransitionKind::Cut,
            duration_ms: None,
            duration_frames: None,
            direction: WipeDirection::Left,
            feather: 0,
            mode: BlendMode::Normal,
        }
    }

    /// Resolve the duration against the current program's frame rate.
    fn resolve(&self, fps: &FrameRate) -> Transition {
        if self.kind == TransitionKind::Cut {
            return Transition::cut();
        }
        let frames = match (self.duration_ms, self.duration_frames) {
            (Some(ms), _) => frames_from_ms(ms, fps),
            (None, Some(frames)) => u64::from(frames),
            (None, None) => frames_from_ms(DEFAULT_SWITCH_MS, fps),
        }
        .clamp(1, MAX_SWITCH_FRAMES);
        Transition::new(self.kind, frames, self.direction, self.feather).with_mode(self.mode)
    }
}

/// A recording request parsed from the wire, before a frame gives it a shape.
#[derive(Clone, Debug, PartialEq, Eq)]
struct RecordRequest {
    /// The absolute file to write.
    path: PathBuf,
    /// Constant-rate factor, 0..=51.
    crf: u8,
}

/// A seek the control thread hands to the worker.
///
/// The manager may send it before `start`, so the worker applies it before its
/// first frame and the stream's media timeline begins at the song position.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct SeekRequest {
    /// The audio engine's target sample.
    master_sample: u64,
    /// Samples per second in `master_sample`.
    rate: u32,
}

/// A record command the control thread hands to the worker.
#[derive(Clone, Debug)]
enum RecordCommand {
    /// Start when the next output frame gives the encoder a shape.
    Start(RecordRequest),
    /// Finalize the live recording, if any.
    Stop,
}

/// The live or most recent recording, for a status line.
#[derive(Clone, Debug, Default)]
struct RecordStatus {
    /// True while a recording is live or waiting for its first frame.
    on: bool,
    /// The file, kept after a stop so the caller can see what was written.
    path: Option<PathBuf>,
    /// Frames accepted by the encoder.
    frames: u64,
    /// Encoded width, or zero before the first frame.
    width: u32,
    /// Encoded height, or zero before the first frame.
    height: u32,
    /// The last encoder failure, if any.
    error: Option<String>,
}

/// The transition the status line reports while one runs.
#[derive(Clone, Debug)]
struct TransitionStatus {
    /// The wire name: `fade`, `blend` or `wipe`.
    kind: String,
    /// The blend mode while a `blend` transition runs, or `normal`.
    mode: String,
    /// Blended frames still to produce.
    remaining: u64,
}

/// A source resolved from the wire form.
///
/// Resolution happens when a `plan` arrives: for a file source the missing
/// width, height and rate are probed once, so the worker never has to guess and
/// a missing file is refused before a run starts.
#[derive(Clone, Debug)]
enum SourceSpec {
    /// The ffmpeg-subprocess source, always compiled.
    Ffmpeg {
        /// The file to decode.
        path: PathBuf,
        /// The forced frame width.
        width: u32,
        /// The forced frame height.
        height: u32,
        /// The forced frame rate.
        fps: FrameRate,
        /// The plan's program-height cap, when one is in force. Kept for the
        /// status line; the worker does not need it because `width`/`height`
        /// already carry the capped shape.
        max_height: Option<u32>,
        /// The plan's frame-rate cap, when one is in force. `fps` already
        /// carries the effective rate, so this is for the status line.
        max_fps: Option<u32>,
        /// True when ffmpeg must scale at decode to reach that shape.
        scale: bool,
    },
    /// The GStreamer file source, only when the `gst` feature is on.
    #[cfg(feature = "gst")]
    Gst {
        /// The file to decode.
        path: PathBuf,
        /// The forced frame width.
        width: u32,
        /// The forced frame height.
        height: u32,
        /// The forced frame rate.
        fps: FrameRate,
    },
    /// The deterministic synthetic source: no decoder and no file.
    Test {
        /// Frame width.
        width: u32,
        /// Frame height.
        height: u32,
        /// Frame rate.
        fps: FrameRate,
        /// How many frames to produce, or `None` for open-ended.
        frames: Option<u64>,
    },
    /// A browser-published camera: raw RGBA frames over a loopback stream.
    Publish {
        /// The id the plan's `sources` map names.
        id: String,
        /// The configured frame width.
        width: u32,
        /// The configured frame height.
        height: u32,
        /// The configured frame rate.
        fps: FrameRate,
    },
    /// A native V4L2 camera captured by one ffmpeg child.
    Camera {
        /// The device node, for example `/dev/video0`.
        device: PathBuf,
        /// The requested capture width.
        width: u32,
        /// The requested capture height.
        height: u32,
        /// The requested capture rate.
        fps: FrameRate,
    },
}

impl SourceSpec {
    /// The name a status line reports before the worker's own source exists.
    fn display_name(&self) -> &'static str {
        match self {
            SourceSpec::Ffmpeg { .. } => "ffmpeg",
            #[cfg(feature = "gst")]
            SourceSpec::Gst { .. } => "gst",
            SourceSpec::Test { .. } => "test-pattern",
            SourceSpec::Publish { .. } => "publish",
            SourceSpec::Camera { .. } => "camera",
        }
    }

    /// The frame shape the source will produce.
    fn dimensions(&self) -> (u32, u32) {
        match self {
            SourceSpec::Ffmpeg { width, height, .. } => (*width, *height),
            #[cfg(feature = "gst")]
            SourceSpec::Gst { width, height, .. } => (*width, *height),
            SourceSpec::Test { width, height, .. } => (*width, *height),
            SourceSpec::Publish { width, height, .. } => (*width, *height),
            SourceSpec::Camera { width, height, .. } => (*width, *height),
        }
    }

    /// The plan's program-height cap, when the source was decoded under one.
    fn max_height(&self) -> Option<u32> {
        match self {
            SourceSpec::Ffmpeg { max_height, .. } => *max_height,
            #[cfg(feature = "gst")]
            SourceSpec::Gst { .. } => None,
            SourceSpec::Test { .. } => None,
            SourceSpec::Publish { .. } => None,
            SourceSpec::Camera { .. } => None,
        }
    }

    /// The plan's frame-rate cap, when the source was decoded under one.
    fn max_fps(&self) -> Option<u32> {
        match self {
            SourceSpec::Ffmpeg { max_fps, .. } => *max_fps,
            #[cfg(feature = "gst")]
            SourceSpec::Gst { .. } => None,
            SourceSpec::Test { .. } => None,
            SourceSpec::Publish { .. } => None,
            SourceSpec::Camera { .. } => None,
        }
    }

    /// The effective rate the worker will produce, capped shape included.
    fn fps(&self) -> FrameRate {
        match self {
            SourceSpec::Ffmpeg { fps, .. } => *fps,
            #[cfg(feature = "gst")]
            SourceSpec::Gst { fps, .. } => *fps,
            SourceSpec::Test { fps, .. } => *fps,
            SourceSpec::Publish { fps, .. } => *fps,
            SourceSpec::Camera { fps, .. } => *fps,
        }
    }

    /// The file a stream sink may draw sound from, if this source has one.
    ///
    /// Only the ffmpeg file source is known to carry the source's audio; a
    /// synthetic pattern has none, and the GStreamer source is video-only for
    /// this slice, so its stream stays silent exactly as before.
    fn audio_path(&self) -> Option<&Path> {
        match self {
            SourceSpec::Ffmpeg { path, .. } => Some(path.as_path()),
            #[cfg(feature = "gst")]
            SourceSpec::Gst { .. } => None,
            SourceSpec::Test { .. } => None,
            SourceSpec::Publish { .. } => None,
            SourceSpec::Camera { .. } => None,
        }
    }
}

/// One sink resolved from the wire form.
#[derive(Clone, Debug)]
enum SinkSpec {
    /// A loopback preview; port `0` asks the OS for a free one.
    Preview {
        /// The requested port, or `0`.
        port: u16,
    },
    /// A loopback broadcast to several viewers; port `0` asks for a free one.
    Broadcast {
        /// The requested port, or `0`.
        port: u16,
        /// The wire format the viewers receive.
        format: BroadcastFormat,
        /// The MJPEG encoder's quality profile.
        profile: BroadcastProfile,
    },
    /// A live H.264 fMP4 (or WebM) stream to one browser; port `0` asks for a
    /// free one.
    Stream {
        /// The requested port, or `0`.
        port: u16,
        /// The container the browser receives.
        format: StreamFormat,
        /// An ffmpeg audio filter chain for the muxed sound, or `None`.
        audio_filter: Option<String>,
    },
    /// A directory of numbered PNGs.
    Png {
        /// Where frames are written.
        dir: PathBuf,
        /// The filename prefix.
        prefix: String,
    },
}

/// What the worker reports about one live sink.
#[derive(Clone, Debug)]
struct SinkStatus {
    /// The sink's wire name.
    name: String,
    /// The bound loopback port, for a preview.
    port: Option<u16>,
    /// The broadcast wire format, for a broadcast.
    format: Option<String>,
    /// The broadcast quality profile, for a broadcast.
    profile: Option<BroadcastProfile>,
}

/// The state a running worker publishes to the control thread.
struct SharedInner {
    /// The inserts the worker builds its pipeline from.
    video_plan: VideoPlan,
    /// The sinks the worker builds, replaced when a new plan arrives.
    sinks: Vec<SinkSpec>,
    /// Whether the stream sink muxes the source's audio. False when Music plays
    /// the sound through the audio engine and paces the pictures to it.
    mux_audio: bool,
    /// How far ahead of the wall clock the worker may run, so a viewer can
    /// buffer a stall out. Zero for every plan that does not ask; a Music plan
    /// sets it (see `readahead_deadline`).
    readahead_ms: u64,
    /// Bumped whenever the inserts change (`plan` or `param`).
    pipeline_generation: u64,
    /// Bumped when a switch lands (a cut, a transition finishing, or a queued
    /// next program starting). A controller watching for an episode handoff
    /// polls this instead of guessing from the clock.
    program_generation: u64,
    /// Bumped only by `plan`, so a sink is not rebound for a `param`.
    sink_generation: u64,
    /// Frames written since the run started.
    frames: u64,
    /// True while the worker should idle without decoding or writing.
    paused: bool,
    /// True while the worker is alive.
    running: bool,
    /// The last source or sink failure, for a status line.
    last_error: Option<String>,
    /// Why the last run ended: `"eof"` for a natural source end, `"error"`
    /// for a fault. `None` until a run has finished, and cleared by a new plan
    /// or start. A clean end clears any stale `last_error`, so a recovered
    /// decoder restart cannot make a finished episode look like a fault.
    end_reason: Option<String>,
    /// The running source's wire name.
    source_name: String,
    /// The live sinks and their bound ports.
    sink_status: Vec<SinkStatus>,
    /// The audio engine's current master sample, or `None` for the wall clock.
    master_sample: Option<u64>,
    /// When `master_sample` arrived, so the worker can advance it between the
    /// supervisor's polls instead of releasing only one frame per poll.
    master_at: Option<Instant>,
    /// Samples per second in `master_sample`.
    rate: u32,
    /// A switch the control thread queued for the worker.
    switch_request: Option<SwitchRequest>,
    /// A seek queued for the worker, possibly before the first frame.
    seek_request: Option<SeekRequest>,
    /// The transition in flight, for a status line.
    transition: Option<TransitionStatus>,
    /// The overlay composited onto every output frame.
    ///
    /// It lives on the shared state, not on [`Engine`], so a `stop`, a `start`
    /// or a new `plan` keeps it; only an `overlay` command with no path clears
    /// it. A worker re-reads it when `overlay_generation` moves.
    overlay: Option<Arc<Overlay>>,
    /// Bumped whenever the overlay is set or cleared.
    overlay_generation: u64,
    /// A record command waiting for the worker to take it.
    record_command: Option<RecordCommand>,
    /// A broadcast quality profile waiting for the worker to take it.
    broadcast_quality: Option<BroadcastProfile>,
    /// The live or most recent recording.
    record: RecordStatus,
}

/// The shared half of the engine: a mutex and nothing else.
struct Shared {
    /// The published run state.
    inner: Mutex<SharedInner>,
}

/// Lock the shared state, recovering from a poisoned mutex rather than
/// panicking: a worker that failed while holding it should not take the control
/// loop with it.
fn lock(shared: &Shared) -> MutexGuard<'_, SharedInner> {
    match shared.inner.lock() {
        Ok(guard) => guard,
        Err(poisoned) => poisoned.into_inner(),
    }
}

/// The video engine's control surface.
///
/// `Engine` owns the current plan and the one worker thread a run may use. It
/// is meant to live on the socket thread; the worker only ever touches the
/// [`Shared`] state behind its mutex.
pub struct Engine {
    /// The resolved source, or `None` before the first plan.
    source: Option<SourceSpec>,
    /// The plan's sinks, used before a worker publishes live ones.
    sinks: Vec<SinkSpec>,
    /// The plan's inserts, kept in step with the shared copy.
    inserts: VideoPlan,
    /// Whether the stream sink muxes the source's audio (default true).
    mux_audio: bool,
    /// The plan's wall-clock read-ahead, in milliseconds (0 for none).
    readahead_ms: u64,
    /// The per-id loopback listeners for browser-published cameras.
    publish: Arc<PublishHub>,
    /// The shared native camera captures (one per device, fanned out).
    cameras: CameraHub,
    /// The always-on vision camera consumer (motion gate; models later).
    vision: Option<VisionWorker>,
    /// Browser-facing camera streams on the shared hub, by watch id.
    camera_watches: BTreeMap<String, CameraWatch>,
    /// The state a worker publishes.
    shared: Arc<Shared>,
    /// Set to ask the worker to stop at its next check.
    stop: Arc<AtomicBool>,
    /// The worker, while one exists.
    worker: Option<JoinHandle<()>>,
    /// A recording armed for the next start while no worker runs.
    armed_record: Option<RecordRequest>,
    /// The live remote-desktop viewer session, when one is open. Owned by
    /// the control thread; the session itself runs on its own thread.
    #[cfg(all(feature = "remote", feature = "serve"))]
    remote: Option<crate::RemoteHost>,
}

impl Engine {
    /// A stopped engine with no plan.
    pub fn new() -> Self {
        Self {
            source: None,
            sinks: Vec::new(),
            inserts: VideoPlan::new(),
            mux_audio: true,
            readahead_ms: 0,
            publish: Arc::new(PublishHub::new()),
            cameras: CameraHub::new(),
            vision: None,
            camera_watches: BTreeMap::new(),
            shared: Arc::new(Shared {
                inner: Mutex::new(SharedInner {
                    video_plan: VideoPlan::new(),
                    sinks: Vec::new(),
                    mux_audio: true,
                    readahead_ms: 0,
                    pipeline_generation: 0,
                    program_generation: 0,
                    sink_generation: 0,
                    frames: 0,
                    paused: false,
                    running: false,
                    last_error: None,
                    end_reason: None,
                    source_name: String::new(),
                    sink_status: Vec::new(),
                    master_sample: None,
                    master_at: None,
                    rate: DEFAULT_MASTER_RATE,
                    switch_request: None,
                    seek_request: None,
                    transition: None,
                    overlay: None,
                    overlay_generation: 0,
                    record_command: None,
                    broadcast_quality: None,
                    record: RecordStatus::default(),
                }),
            }),
            stop: Arc::new(AtomicBool::new(false)),
            worker: None,
            armed_record: None,
            #[cfg(all(feature = "remote", feature = "serve"))]
            remote: None,
        }
    }

    /// True while a worker is alive and has not reported itself finished.
    fn is_running(&self) -> bool {
        let inner = lock(&self.shared);
        inner.running
            && self
                .worker
                .as_ref()
                .map(|handle| !handle.is_finished())
                .unwrap_or(false)
    }

    /// Join a worker that has already finished, so a later start is clean.
    ///
    /// The join is safe to call only when `is_finished()` is true, which makes
    /// it non-blocking.
    fn reap_if_finished(&mut self) {
        let finished = self
            .worker
            .as_ref()
            .map(|handle| handle.is_finished())
            .unwrap_or(false);
        if !finished {
            return;
        }
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
        let mut inner = lock(&self.shared);
        inner.running = false;
    }

    /// Replace the stored plan and publish it to a live worker.
    fn adopt_plan(
        &mut self,
        source: SourceSpec,
        sinks: Vec<SinkSpec>,
        inserts: VideoPlan,
        mux_audio: bool,
        readahead_ms: u64,
    ) {
        self.reap_if_finished();
        {
            let mut inner = lock(&self.shared);
            inner.video_plan = inserts.clone();
            inner.sinks = sinks.clone();
            inner.mux_audio = mux_audio;
            inner.readahead_ms = readahead_ms;
            inner.pipeline_generation += 1;
            inner.sink_generation += 1;
            // A new plan replaces the program intent, so a switch queued for
            // the old one must not fire against it.
            inner.switch_request = None;
            if !inner.running {
                inner.source_name = source.display_name().to_string();
                inner.sink_status = sink_specs_to_status(&sinks);
                inner.frames = 0;
                inner.last_error = None;
                inner.end_reason = None;
            }
        }
        self.source = Some(source);
        self.sinks = sinks;
        self.inserts = inserts;
        self.mux_audio = mux_audio;
        self.readahead_ms = readahead_ms;
    }
}

impl Default for Engine {
    fn default() -> Self {
        Self::new()
    }
}

/// Handle one request line and return one reply line.
///
/// The reply is always a single compact JSON object; a malformed request is
/// `{"ok":0,"error":"..."}` rather than a panic, so a bad client costs one line
/// and nothing else.
pub fn handle_line(engine: &mut Engine, line: &str) -> String {
    let value: Value = match serde_json::from_str(line) {
        Ok(value) => value,
        Err(_) => return error_line("request is not valid JSON"),
    };
    let object = match value.as_object() {
        Some(object) => object,
        None => return error_line("request must be a JSON object"),
    };
    let command = match object.get("cmd").and_then(Value::as_str) {
        Some(command) => command,
        None => return error_line("request has no \"cmd\" string"),
    };
    match command {
        "video" => handle_video(engine, object),
        "param" => handle_param(engine, object),
        other => error_line(format_args!(
            "unknown command {other:?}; expected \"video\" or \"param\""
        )),
    }
}

/// Dispatch a `video` request.
fn handle_video(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let action = match object.get("action").and_then(Value::as_str) {
        Some(action) => action,
        None => {
            return error_line(
                "video needs \"action\": plan, replan, start, stop, pause, resume, switch, seek, clock, overlay, record, broadcast_quality, cameras, camera_watch_start, camera_watch_stop, camera_watch_status, vision_start, vision_stop, vision_status, vision_frame, vision_hold or status",
            )
        }
    };
    match action {
        "plan" => plan_command(engine, object),
        "replan" => replan_command(engine, object),
        "start" => start_command(engine),
        "stop" => stop_command(engine),
        "pause" => pause_command(engine),
        "resume" => resume_command(engine),
        "switch" => switch_command(engine, object),
        "seek" => seek_command(engine, object),
        "clock" => clock_command(engine, object),
        "overlay" => overlay_command(engine, object),
        "record" => record_command(engine, object),
        "broadcast_quality" => broadcast_quality_command(engine, object),
        "remote_begin" | "remote_answer" | "remote_ice" | "remote_input" | "remote_camera"
        | "remote_poll" | "remote_close" => remote_command(engine, object, action),
        "cameras" => cameras_command(&engine.cameras),
        "camera_watch_start" => camera_watch_start_command(engine, object),
        "camera_watch_stop" => camera_watch_stop_command(engine, object),
        "camera_watch_status" => camera_watch_status_command(engine),
        "vision_start" => vision_start_command(engine, object),
        "vision_stop" => vision_stop_command(engine),
        "vision_status" => vision_status_command(engine),
        "vision_frame" => vision_frame_command(engine),
        "vision_hold" => vision_hold_command(engine, object),
        "status" => status_command(engine),
        other => error_line(format_args!(
            "unknown video action {other:?}; expected plan, replan, start, stop, pause, resume, switch, seek, clock, overlay, record, broadcast_quality, cameras, camera_watch_start, camera_watch_stop, camera_watch_status, vision_start, vision_stop, vision_status, vision_frame, vision_hold or status"
        )),
    }
}

/// `{"cmd":"video","action":"plan","plan":{...}}`: replace the stored plan.
fn plan_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let plan = match object.get("plan").and_then(Value::as_object) {
        Some(plan) => plan,
        None => return error_line("video plan needs a \"plan\" object"),
    };
    let mut inserts = match parse_inserts(plan) {
        Ok(inserts) => inserts,
        Err(message) => return error_line(message),
    };
    inserts.geometry = match parse_geometry(plan) {
        Ok(geometry) => geometry,
        Err(message) => return error_line(message),
    };
    inserts.timeline = match parse_timeline(plan) {
        Ok(timeline) => timeline,
        Err(message) => return error_line(message),
    };
    inserts.time = match parse_time(plan) {
        Ok(time) => time,
        Err(message) => return error_line(message),
    };
    let max_height = match parse_max_height(plan) {
        Ok(max_height) => max_height,
        Err(message) => return error_line(message),
    };
    let max_fps = match parse_max_fps(plan) {
        Ok(max_fps) => max_fps,
        Err(message) => return error_line(message),
    };
    // The per-source catalog must exist before `parse_source` can resolve a
    // `kind: publish` program. Binding happens below, after every other check,
    // so a refused plan leaves no listener behind.
    let catalog = match parse_publish_sources(plan) {
        Ok(catalog) => catalog,
        Err(message) => return error_line(message),
    };
    // Geometry wins over the cap: its coordinates are source pixels, and a
    // size-changing op must keep working. A plan with any geometry never caps,
    // even if a caller sent both.
    let cap = if inserts.geometry.is_some() {
        None
    } else {
        max_height
    };
    // A frame-rate cap also yields to anything that owns the timeline: geometry
    // changes the pixels per frame, and a timeline or speed stage changes which
    // source frame is due, so a decode-time drop would fight it.
    let fps_cap =
        if inserts.geometry.is_some() || inserts.timeline.is_some() || inserts.time.is_some() {
            None
        } else {
            max_fps
        };
    let source = match parse_source(plan, cap, fps_cap, &catalog) {
        Ok(source) => source,
        Err(message) => return error_line(message),
    };
    let sinks = match parse_sinks(plan) {
        Ok(sinks) => sinks,
        Err(message) => return error_line(message),
    };
    // Music's audio-engine path sends a video-only stream: the sound is played
    // by jawnos-audio, whose transport is the master clock the supervisor feeds
    // back to this worker. Absent means the stream muxes the source's audio.
    let mux_audio = match plan.get("mux_audio") {
        None | Some(Value::Null) => true,
        Some(Value::Bool(value)) => *value,
        Some(Value::Number(value)) => value.as_f64().map(|v| v != 0.0).unwrap_or(false),
        _ => return error_line("plan \"mux_audio\" must be true or false"),
    };
    // Music asks for a wall-clock read-ahead so a stall upstream does not drain
    // the browser's buffer; every other plan leaves it out (0).
    let readahead_ms = match parse_readahead_ms(plan) {
        Ok(readahead) => readahead,
        Err(message) => return error_line(message),
    };

    // Repair is the read gate from the design: an unknown effect is dropped and
    // a known control is clamped. What repair could not fix is a real problem.
    let repair = inserts.repair();
    if let Some(geometry) = &inserts.geometry {
        let (width, height) = source.dimensions();
        if let Err(error) = geometry.output_dimensions(width, height) {
            return error_line(format_args!("geometry is invalid: {error}"));
        }
    }
    let problems = match inserts.validate() {
        Ok(()) => Vec::new(),
        Err(problems) => problems,
    };
    let source_name = source.display_name().to_string();
    // Bind (or reuse) one loopback listener per published camera. The reply's
    // `publish_ports` is what a browser needs to start sending frames.
    let publish_ports = match engine.publish.install(&catalog) {
        Ok(ports) => ports,
        Err(message) => return error_line(message),
    };
    engine.adopt_plan(source, sinks, inserts, mux_audio, readahead_ms);

    json!({
        "ok": 1,
        "source": source_name,
        "inserts": engine.inserts.names(),
        "geometry": engine.inserts.geometry_names(),
        "timeline": engine.inserts.timeline_names(),
        "time": time_json(&engine.inserts),
        "sinks": sink_specs_json(&engine.sinks),
        "publish_ports": publish_ports,
        "dropped": dropped_json(&repair),
        "clamped": clamped_json(&repair),
        "problems": problems_json(&problems),
        "repair": repair.to_string(),
        "running": engine.is_running(),
        "mux_audio": mux_audio,
        "readahead_ms": readahead_ms,
    })
    .to_string()
}

/// `{"cmd":"video","action":"replan","plan":{...}}`: change a run's inserts,
/// geometry and timeline without restarting the decoder or encoder.
///
/// A colour or insert change is a picture-only edit. The worker rebuilds its
/// effect chain when `pipeline_generation` moves and keeps every sink, so a
/// replan that leaves the output size alone applies in place and the stream
/// never gaps. A change that would resize the output cannot be applied in place:
/// the stream sink is bound once at its size, so it is refused with
/// [`{"ok":1,"rebind":true}`] and the caller restarts the run.
///
/// `source` and `sinks` in the plan are deliberately ignored — a replan never
/// changes the program or its outputs, only what is drawn onto it.
fn replan_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let Some(source) = engine.source.clone() else {
        return error_line("no video plan is loaded; send a video plan first");
    };
    let plan = match object.get("plan").and_then(Value::as_object) {
        Some(plan) => plan,
        None => return error_line("replan needs a \"plan\" object"),
    };
    let mut inserts = match parse_inserts(plan) {
        Ok(inserts) => inserts,
        Err(message) => return error_line(message),
    };
    inserts.geometry = match parse_geometry(plan) {
        Ok(geometry) => geometry,
        Err(message) => return error_line(message),
    };
    inserts.timeline = match parse_timeline(plan) {
        Ok(timeline) => timeline,
        Err(message) => return error_line(message),
    };
    inserts.time = match parse_time(plan) {
        Ok(time) => time,
        Err(message) => return error_line(message),
    };

    // Repair and validate exactly as `plan`: an unknown effect is dropped and a
    // known control is clamped, and an unrepresentable geometry is refused.
    let repair = inserts.repair();
    let (source_width, source_height) = source.dimensions();
    let new_dimensions = match &inserts.geometry {
        Some(geometry) => match geometry.output_dimensions(source_width, source_height) {
            Ok(dimensions) => dimensions,
            Err(error) => return error_line(format_args!("geometry is invalid: {error}")),
        },
        None => (source_width, source_height),
    };
    let problems = match inserts.validate() {
        Ok(()) => Vec::new(),
        Err(problems) => problems,
    };

    // The current output size is the stored plan's geometry walked by dimension,
    // or the source shape when that plan has no geometry.
    let current_dimensions = match &engine.inserts.geometry {
        Some(geometry) => geometry
            .output_dimensions(source_width, source_height)
            .unwrap_or((source_width, source_height)),
        None => (source_width, source_height),
    };
    if current_dimensions != new_dimensions {
        // A size change needs a fresh sink, so the caller must restart the run.
        // Nothing is stored: the plan still describes the frame on screen.
        return json!({ "ok": 1, "rebind": true }).to_string();
    }
    // A speed change needs a fresh source wrapper, which is the same restart
    // shape: the caller re-sends `plan`/`start`, and that worker builds the new
    // retimed source. Nothing is stored here.
    if inserts.time != engine.inserts.time {
        return json!({ "ok": 1, "rebind": true }).to_string();
    }

    // Same size: apply in place. Setting the stored inserts and moving only the
    // pipeline generation rebuilds the effect chain; `sink_generation`, `sinks`,
    // `source` and `running` are left exactly as they were.
    engine.inserts = inserts.clone();
    {
        let mut inner = lock(&engine.shared);
        inner.video_plan = inserts.clone();
        inner.pipeline_generation += 1;
    }
    let running = engine.is_running();
    json!({
        "ok": 1,
        "rebind": false,
        "running": running,
        "inserts": engine.inserts.names(),
        "geometry": engine.inserts.geometry_names(),
        "timeline": engine.inserts.timeline_names(),
        "time": time_json(&engine.inserts),
        "dropped": dropped_json(&repair),
        "clamped": clamped_json(&repair),
        "problems": problems_json(&problems),
    })
    .to_string()
}

/// `{"cmd":"video","action":"switch","source":{...},"transition":{...}}`:
/// change the program source, now or at the next start.
///
/// A switch is the only command that touches the *source* of a live run. The
/// worker builds the target itself ([`Source`] is not `Send`), so the reply only
/// promises that the request is queued; a target that fails to build leaves the
/// current program on air and records `last_error`.
fn switch_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    if engine.source.is_none() {
        return error_line("load a plan first; there is no program to switch from");
    }
    match object.get("source") {
        Some(source) if !source.is_null() => {}
        _ => return error_line("switch needs a \"source\" object naming what to show next"),
    }
    let source = match parse_source(
        object,
        engine.source.as_ref().and_then(SourceSpec::max_height),
        engine.source.as_ref().and_then(SourceSpec::max_fps),
        &engine.publish.catalog(),
    ) {
        Ok(source) => source,
        Err(message) => return error_line(message),
    };
    let transition = match parse_transition(object) {
        Ok(transition) => transition,
        Err(message) => return error_line(message),
    };
    let at_end = match object.get("when") {
        None | Some(Value::Null) => false,
        Some(Value::String(when)) if when.as_str() == "now" => false,
        Some(Value::String(when)) if when.as_str() == "end" => true,
        _ => return error_line("switch \"when\" must be \"now\" or \"end\""),
    };
    let source_name = source.display_name().to_string();

    if !engine.is_running() {
        engine.reap_if_finished();
        engine.source = Some(source);
        {
            let mut inner = lock(&engine.shared);
            if !inner.running {
                inner.source_name = source_name.clone();
                inner.transition = None;
                inner.last_error = None;
                inner.end_reason = None;
            }
        }
        return json!({ "ok": 1, "queued": false, "source": source_name }).to_string();
    }

    {
        let mut inner = lock(&engine.shared);
        inner.switch_request = Some(SwitchRequest {
            source,
            transition: transition.clone(),
            at_end,
        });
    }
    json!({
        "ok": 1,
        "queued": true,
        "source": source_name,
        "when": if at_end { "end" } else { "now" },
        "transition": {
            "kind": transition.kind.as_str(),
            "mode": transition.mode.as_str(),
            "duration_ms": transition.duration_ms,
            "duration": transition.duration_frames,
            "direction": transition.direction.as_str(),
            "feather": transition.feather,
        },
    })
    .to_string()
}

/// `{"cmd":"video","action":"start"}`: validate the plan and spawn one worker.
fn start_command(engine: &mut Engine) -> String {
    if engine.is_running() {
        return error_line("a video run is already active; stop it before starting another");
    }
    engine.reap_if_finished();
    let Some(source) = engine.source.clone() else {
        return error_line("no video plan is loaded; send a video plan first");
    };
    let sinks = engine.sinks.clone();
    if sinks.is_empty() {
        return error_line("the plan has no sinks; add a preview or png sink");
    }

    let armed_record = engine.armed_record.take();
    let mut inserts = engine.inserts.clone();
    let repair = inserts.repair();
    if let Err(problems) = inserts.validate() {
        return json!({
            "ok": 0,
            "error": "the plan is still invalid after repair",
            "problems": problems_json(&problems),
        })
        .to_string();
    }

    {
        let mut inner = lock(&engine.shared);
        inner.video_plan = inserts.clone();
        inner.sinks = sinks.clone();
        inner.mux_audio = engine.mux_audio;
        inner.pipeline_generation += 1;
        inner.sink_generation += 1;
        inner.frames = 0;
        inner.last_error = None;
        inner.end_reason = None;
        inner.running = true;
        inner.paused = false;
        inner.switch_request = None;
        inner.transition = None;
        inner.source_name = source.display_name().to_string();
        inner.sink_status = sink_specs_to_status(&sinks);
        inner.record_command = None;
        inner.record = match &armed_record {
            Some(request) => RecordStatus {
                on: true,
                path: Some(request.path.clone()),
                ..RecordStatus::default()
            },
            None => RecordStatus::default(),
        };
    }
    engine.inserts = inserts;
    engine.stop.store(false, Ordering::SeqCst);

    let shared = Arc::clone(&engine.shared);
    let stop = Arc::clone(&engine.stop);
    let publish = Arc::clone(&engine.publish);
    let cameras = engine.cameras.clone();
    let worker_source = source.clone();
    let worker_sinks = sinks.clone();
    let worker_record = armed_record.clone();
    let spawned = thread::Builder::new()
        .name("jawn-video".to_string())
        .spawn(move || {
            run_worker(
                worker_source,
                worker_sinks,
                shared,
                stop,
                worker_record,
                publish,
                cameras,
            )
        });

    match spawned {
        Ok(handle) => {
            engine.worker = Some(handle);
            json!({
                "ok": 1,
                "running": true,
                "source": source.display_name(),
                "sinks": sink_specs_json(&sinks),
                "repair": repair.to_string(),
            })
            .to_string()
        }
        Err(error) => {
            let mut inner = lock(&engine.shared);
            inner.running = false;
            inner.record.on = false;
            inner.last_error = Some(format!("could not spawn the video worker: {error}"));
            drop(inner);
            engine.armed_record = armed_record;
            error_line(format_args!("could not spawn the video worker: {error}"))
        }
    }
}

/// `{"cmd":"video","action":"stop"}`: ask the worker to stop and join it.
///
/// Idempotent: stopping a stopped engine answers `ok:1` and `running:false`.
fn stop_command(engine: &mut Engine) -> String {
    stop_command_within(engine, STOP_JOIN_TIMEOUT)
}

/// Stop with an explicit join deadline (the wire `stop` uses
/// [`STOP_JOIN_TIMEOUT`]; tests pass a short one for a wedged worker).
///
/// The join is bounded: this control loop is single-threaded, so an unbounded
/// join would let one wedged worker block `status`/`pause` forever. On
/// timeout the handle goes back into `engine.worker`, `running` stays true,
/// and the reply is `ok:0` — a later `stop` sets the flag again and retries
/// the join, and `status` keeps reporting the worker as running meanwhile.
fn stop_command_within(engine: &mut Engine, timeout: Duration) -> String {
    engine.stop.store(true, Ordering::SeqCst);
    if let Some(handle) = engine.worker.take() {
        let deadline = Instant::now() + timeout;
        loop {
            if handle.is_finished() {
                let _ = handle.join();
                break;
            }
            let now = Instant::now();
            if now >= deadline {
                engine.worker = Some(handle);
                return error_line("the video worker did not stop in time");
            }
            thread::sleep(STOP_POLL_INTERVAL.min(deadline - now));
        }
    }
    engine.armed_record = None;
    {
        let mut inner = lock(&engine.shared);
        inner.running = false;
        // A stopped run is not paused: the next start begins moving frames.
        inner.paused = false;
        // Drop a switch or record the stopped worker never took. The worker
        // finalizes a live recording before it returns, so the file is closed.
        inner.switch_request = None;
        inner.transition = None;
        inner.record_command = None;
        inner.record.on = false;
    }
    json!({ "ok": 1, "running": false }).to_string()
}

/// `{"cmd":"video","action":"clock","master_sample":N,"rate":48000}`:
/// publish the audio engine's position, or clear it when `master_sample` is
/// absent or `null`. The worker reads it on its next frame, so this never needs
/// a restart.
fn clock_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let master_sample = match optional_u64(object, "master_sample") {
        Ok(sample) => sample,
        Err(message) => return error_line(message),
    };
    let rate = match optional_u32(object, "rate") {
        Ok(None) => DEFAULT_MASTER_RATE,
        Ok(Some(0)) => return error_line("rate must be greater than zero"),
        Ok(Some(rate)) => rate,
        Err(message) => return error_line(message),
    };
    {
        let mut inner = lock(&engine.shared);
        inner.master_sample = master_sample;
        inner.master_at = master_sample.map(|_| Instant::now());
        inner.rate = rate;
    }
    json!({
        "ok": 1,
        "clock": {
            "mode": if master_sample.is_some() { "master" } else { "wall" },
            "master_sample": master_sample,
            "rate": rate,
        }
    })
    .to_string()
}

/// `{"cmd":"video","action":"pause"}`: stop presenting frames without
/// touching the worker, decoder, encoder, sinks or the MSE stream.
///
/// Idempotent: pausing a paused run answers `ok:1` and `paused:true`. The
/// worker keeps every piece of run state and simply idles; the browser keeps
/// showing the last frame it received.
fn pause_command(engine: &mut Engine) -> String {
    {
        let mut inner = lock(&engine.shared);
        inner.paused = true;
    }
    json!({ "ok": 1, "paused": true }).to_string()
}

/// `{"cmd":"video","action":"resume"}`: let the worker present frames
/// again from where it paused. Idempotent, and never a restart.
fn resume_command(engine: &mut Engine) -> String {
    {
        let mut inner = lock(&engine.shared);
        inner.paused = false;
    }
    json!({ "ok": 1, "paused": false }).to_string()
}

/// `{"cmd":"video","action":"seek","master_sample":N,"rate":48000}`:
/// move the program to the audio engine's position.
///
/// The request is stored, not applied here: the worker takes it at the top of
/// its loop, before the next `next_frame`, so a seek sent before `start` still
/// lands before the first frame. `master_sample`/`rate` are also published so a
/// status line and the worker's clock agree with the target immediately.
fn seek_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let master_sample = match optional_u64(object, "master_sample") {
        Ok(Some(sample)) => sample,
        Ok(None) => return error_line("seek needs a non-negative integer \"master_sample\""),
        Err(message) => return error_line(message),
    };
    let rate = match optional_u32(object, "rate") {
        Ok(None) => DEFAULT_MASTER_RATE,
        Ok(Some(0)) => return error_line("rate must be greater than zero"),
        Ok(Some(rate)) => rate,
        Err(message) => return error_line(message),
    };
    {
        let mut inner = lock(&engine.shared);
        inner.seek_request = Some(SeekRequest {
            master_sample,
            rate,
        });
        inner.master_sample = Some(master_sample);
        inner.master_at = Some(Instant::now());
        inner.rate = rate;
    }
    json!({
        "ok": 1,
        "seek": {
            "master_sample": master_sample,
            "rate": rate,
        }
    })
    .to_string()
}

/// `{"cmd":"video","action":"status"}`: report without joining or mutating.
fn status_command(engine: &Engine) -> String {
    let inner = lock(&engine.shared);
    let running = inner.running
        && engine
            .worker
            .as_ref()
            .map(|handle| !handle.is_finished())
            .unwrap_or(false);
    let source = if inner.source_name.is_empty() {
        engine
            .source
            .as_ref()
            .map(|spec| spec.display_name().to_string())
    } else {
        Some(inner.source_name.clone())
    };
    let sink_status = if inner.sink_status.is_empty() {
        sink_specs_to_status(&engine.sinks)
    } else {
        inner.sink_status.clone()
    };
    let sinks: Vec<Value> = sink_status
        .iter()
        .map(|status| {
            let mut entry = json!({ "name": &status.name });
            if let Some(port) = status.port {
                entry["port"] = json!(port);
            }
            if let Some(format) = &status.format {
                entry["format"] = json!(format);
            }
            if let Some(profile) = status.profile {
                entry["profile"] = json!({
                    "q": profile.q,
                    "height": profile.height,
                    "name": profile.name(),
                });
            }
            entry
        })
        .collect();
    let clock = json!({
        "mode": if inner.master_sample.is_some() { "master" } else { "wall" },
        "master_sample": inner.master_sample,
        "rate": inner.rate,
    });
    let program = source.clone();
    let transition = inner
        .transition
        .as_ref()
        .map(|status| json!({ "kind": &status.kind, "mode": &status.mode, "remaining": status.remaining }));
    let overlay = inner.overlay.as_ref().map(|overlay| {
        json!({
            "width": overlay.width(),
            "height": overlay.height(),
            "x": overlay.x(),
            "y": overlay.y(),
            "opacity": overlay.opacity(),
        })
    });
    let armed = engine.armed_record.is_some() && !running;
    let recording = record_status_json(&inner.record, armed);
    // `current` reads the cache and never probes: the Music and Studio routes
    // poll `status` often, and a probe forks ffmpeg.
    let hwaccel = hwaccel_json(hwaccel::current());
    let max_height = engine.source.as_ref().and_then(SourceSpec::max_height);
    let max_fps = engine.source.as_ref().and_then(SourceSpec::max_fps);
    let fps = engine.source.as_ref().map(|spec| {
        let fps = spec.fps();
        json!({
            "numerator": fps.numerator,
            "denominator": fps.denominator,
            "value": fps.as_f64(),
        })
    });
    json!({
        "ok": 1,
        "pid": std::process::id(),
        "protocol": 1,
        "running": running,
        "paused": running && inner.paused,
        "frames": inner.frames,
        "source": source,
        "program": program,
        "transition": transition,
        "sinks": sinks,
        "publish_ports": engine.publish.ports(),
        "inserts": engine.inserts.names(),
        "geometry": engine.inserts.geometry_names(),
        "timeline": engine.inserts.timeline_names(),
        "time": time_json(&engine.inserts),
        "controls": inserts_json(&engine.inserts),
        "clock": clock,
        "overlay": overlay,
        "mux_audio": inner.mux_audio,
        "readahead_ms": inner.readahead_ms,
        "program_generation": inner.program_generation,
        "recording": recording,
        "hwaccel": hwaccel,
        "max_height": max_height,
        "max_fps": max_fps,
        "fps": fps,
        "last_error": &inner.last_error,
        "end_reason": &inner.end_reason,
    })
    .to_string()
}

/// The `hwaccel` status object: the cached decision, never a probe.
///
/// `None` means the stream encoder has not asked yet, so the status says
/// `unprobed` rather than guessing. Once the probe has run, the name is the
/// encoder in use (after any runtime hardware-failure latch).
fn hwaccel_json(current: Option<crate::HwEncoder>) -> Value {
    match current {
        Some(encoder) => json!({ "encoder": encoder.name(), "probed": true }),
        None => json!({ "encoder": "unprobed", "probed": false }),
    }
}

/// `{"cmd":"video","action":"broadcast_quality","q":N,"height":H}` (or a
/// `profile` tier name): change the live MJPEG broadcast encoder's quality
/// without replanning the program or restarting the decoder.
///
/// The worker drops and respawns only the encoder on its next frame; the
/// listener, the bound port and every viewer stay attached. With no worker the
/// stored plan is updated so the next start binds the new profile.
fn broadcast_quality_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let profile = match parse_broadcast_profile(object) {
        Ok(profile) => profile,
        Err(message) => return error_line(message),
    };
    let has_broadcast = engine
        .sinks
        .iter()
        .any(|sink| matches!(sink, SinkSpec::Broadcast { .. }));
    if !has_broadcast {
        return error_line("there is no broadcast sink to set the quality on");
    }

    for sink in engine.sinks.iter_mut() {
        if let SinkSpec::Broadcast {
            profile: stored, ..
        } = sink
        {
            *stored = profile;
        }
    }
    let running = engine.is_running();
    {
        let mut inner = lock(&engine.shared);
        for sink in inner.sinks.iter_mut() {
            if let SinkSpec::Broadcast {
                profile: stored, ..
            } = sink
            {
                *stored = profile;
            }
        }
        for status in inner.sink_status.iter_mut() {
            if status.name == "broadcast" {
                status.profile = Some(profile);
            }
        }
        if running {
            inner.broadcast_quality = Some(profile);
        }
    }
    json!({
        "ok": 1,
        "broadcast": {
            "q": profile.q,
            "height": profile.height,
            "name": profile.name(),
        },
        "queued": running,
    })
    .to_string()
}

/// `{"cmd":"video","action":"overlay","path":"...","width":W,"height":H,"x":0,"y":0,"opacity":100}`:
/// load an overlay image, or clear it when `path` is absent or `null`.
///
/// The file is tightly packed RGBA8: exactly `width * height * 4` bytes. It is
/// read once, here on the control thread, and validated before anything is
/// published; a bad path, a wrong length or an oversized image leaves the
/// overlay already in place untouched. The worker picks up the new image on its
/// next frame without restarting. The overlay survives `stop`, `start` and a
/// new `plan`; only this command with no `path` clears it.
fn overlay_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let path = match object.get("path") {
        None | Some(Value::Null) => None,
        Some(Value::String(path)) if !path.is_empty() => Some(PathBuf::from(path)),
        Some(Value::String(_)) => return error_line("overlay \"path\" must not be empty"),
        Some(_) => return error_line("overlay \"path\" must be a string"),
    };

    let Some(path) = path else {
        {
            let mut inner = lock(&engine.shared);
            inner.overlay = None;
            inner.overlay_generation += 1;
        }
        return json!({ "ok": 1, "overlay": Value::Null, "running": engine.is_running() })
            .to_string();
    };

    let width = match optional_u32(object, "width") {
        Ok(Some(0)) | Ok(None) => return error_line("overlay needs a non-zero \"width\""),
        Ok(Some(width)) => width,
        Err(message) => return error_line(message),
    };
    let height = match optional_u32(object, "height") {
        Ok(Some(0)) | Ok(None) => return error_line("overlay needs a non-zero \"height\""),
        Ok(Some(height)) => height,
        Err(message) => return error_line(message),
    };
    let x = match optional_i32(object, "x") {
        Ok(x) => x,
        Err(message) => return error_line(message),
    };
    let y = match optional_i32(object, "y") {
        Ok(y) => y,
        Err(message) => return error_line(message),
    };
    let opacity = match optional_u32(object, "opacity") {
        Ok(None) => 100,
        Ok(Some(opacity)) => opacity.min(100),
        Err(message) => return error_line(message),
    };

    let overlay = match Overlay::load(&path, width, height, x, y, opacity as u8) {
        Ok(overlay) => overlay,
        Err(error) => return error_line(format_args!("overlay: {error}")),
    };
    let response = json!({
        "ok": 1,
        "overlay": {
            "width": overlay.width(),
            "height": overlay.height(),
            "x": overlay.x(),
            "y": overlay.y(),
            "opacity": overlay.opacity(),
        },
        "running": engine.is_running(),
    });
    {
        let mut inner = lock(&engine.shared);
        inner.overlay = Some(Arc::new(overlay));
        inner.overlay_generation += 1;
    }
    response.to_string()
}

/// `{"cmd":"video","action":"record","on":true,"path":"...","crf":30}` or
/// `{"cmd":"video","action":"record","on":false}`: start or finish writing the
/// final program frames to a file.
///
/// With no worker the request is armed and the reply says `armed:true`; the
/// next `start` hands it to the worker. With a worker it is queued and the
/// reply says `queued:true`; the encoder starts on the next output frame,
/// whose size and the program's rate it needs. A stop is queued too and this
/// call waits, bounded, for the worker to close ffmpeg's stdin and reap it, so
/// a following `stop` or a file read sees the finalized container.
///
/// Recording is best effort: a spawn or encode failure is published in
/// `status.recording.error` and never stops the preview.
fn record_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let on = match object.get("on") {
        Some(Value::Bool(on)) => *on,
        Some(_) => return error_line("record \"on\" must be a boolean"),
        None => return error_line("record needs \"on\": true or false"),
    };

    if on {
        let request = match parse_record_request(object) {
            Ok(request) => request,
            Err(message) => return error_line(message),
        };
        if !engine.is_running() {
            engine.reap_if_finished();
            engine.armed_record = Some(request.clone());
            {
                let mut inner = lock(&engine.shared);
                inner.record = RecordStatus {
                    on: false,
                    path: Some(request.path.clone()),
                    ..RecordStatus::default()
                };
                inner.record_command = None;
            }
            return json!({
                "ok": 1,
                "armed": true,
                "queued": false,
                "path": request.path.to_string_lossy(),
                "crf": request.crf,
            })
            .to_string();
        }

        {
            let mut inner = lock(&engine.shared);
            inner.record_command = Some(RecordCommand::Start(request.clone()));
        }
        return json!({
            "ok": 1,
            "armed": false,
            "queued": true,
            "path": request.path.to_string_lossy(),
            "crf": request.crf,
        })
        .to_string();
    }

    engine.armed_record = None;
    if !engine.is_running() {
        let mut inner = lock(&engine.shared);
        inner.record.on = false;
        inner.record_command = None;
        return json!({
            "ok": 1,
            "recording": record_status_json(&inner.record, false),
        })
        .to_string();
    }

    {
        let mut inner = lock(&engine.shared);
        inner.record_command = Some(RecordCommand::Stop);
    }
    wait_for_record_stop(engine);
    let inner = lock(&engine.shared);
    json!({
        "ok": 1,
        "recording": record_status_json(&inner.record, false),
    })
    .to_string()
}

/// Validate a `record on:true` request.
///
/// The manager reserves the name with `O_EXCL`, so an existing zero-byte file
/// is ours to fill; anything with bytes in it belongs to someone else and is
/// refused. The extension selects the encoder, and a relative path is refused
/// because the manager and the engine would resolve it differently.
fn parse_record_request(object: &Map<String, Value>) -> Result<RecordRequest, String> {
    let path = match object.get("path").and_then(Value::as_str) {
        Some(path) if !path.is_empty() => PathBuf::from(path),
        Some(_) => return Err("record \"path\" must not be empty".to_string()),
        None => {
            return Err("record needs an absolute \"path\" ending .webm, .mp4 or .mov".to_string())
        }
    };
    record_codec_for_path(&path).map_err(|error| error.to_string())?;

    match fs::metadata(&path) {
        Ok(metadata) if metadata.len() > 0 => {
            return Err(format!(
                "record path {} already exists and is not empty",
                path.display()
            ))
        }
        Ok(_) => {}
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => {
            return Err(format!("record path {}: {error}", path.display()));
        }
    }

    let crf = match optional_u32(object, "crf")? {
        None => DEFAULT_RECORD_CRF,
        Some(crf) if crf <= u32::from(MAX_RECORD_CRF) => crf as u8,
        Some(_) => return Err(format!("record crf must be between 0 and {MAX_RECORD_CRF}")),
    };
    Ok(RecordRequest { path, crf })
}

/// The `recording` object a status reply carries.
fn record_status_json(record: &RecordStatus, armed: bool) -> Value {
    let path = match &record.path {
        Some(path) => Value::String(path.to_string_lossy().into_owned()),
        None => Value::Null,
    };
    json!({
        "on": record.on,
        "armed": armed,
        "path": path,
        "frames": record.frames,
        "width": record.width,
        "height": record.height,
        "error": record.error,
    })
}

/// Wait, bounded, for the worker to take a queued stop and finalize the file.
///
/// The worker takes the command between frames and then closes stdin and waits
/// for ffmpeg, so this normally returns in a frame or two. A dead worker or a
/// stalled encoder must not hang the control socket, hence the deadline.
fn wait_for_record_stop(engine: &Engine) {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        {
            let inner = lock(&engine.shared);
            let worker_alive = inner.running
                && engine
                    .worker
                    .as_ref()
                    .map(|handle| !handle.is_finished())
                    .unwrap_or(false);
            if !worker_alive || (inner.record_command.is_none() && !inner.record.on) {
                return;
            }
        }
        if Instant::now() >= deadline {
            return;
        }
        thread::sleep(Duration::from_millis(2));
    }
}

/// `{"cmd":"param","target":"video","name":"brightness.level","value":58}`.
///
/// The value is the plan's natural unit. A float is rounded to the nearest
/// integer and `repair()` clamps it, so a UI that sends `0.58` or `580` still
/// lands on the effect's own range.
fn handle_param(engine: &mut Engine, object: &Map<String, Value>) -> String {
    match object.get("target").and_then(Value::as_str) {
        Some("video") => {}
        Some(other) => return error_line(format_args!("param target {other:?} is not \"video\"")),
        None => return error_line("param needs \"target\": \"video\""),
    }
    let name = match object.get("name").and_then(Value::as_str) {
        Some(name) if !name.is_empty() => name,
        _ => return error_line("param needs a \"name\" like \"brightness.level\""),
    };
    let Some((effect, control)) = name.rsplit_once('.') else {
        return error_line(
            "param name must be \"<effect>.<control>\", for example \"brightness.level\"",
        );
    };
    let value = match object.get("value") {
        Some(value) => value,
        None => return error_line("param needs a \"value\""),
    };

    let Some(index) = engine
        .inserts
        .inserts
        .iter()
        .position(|insert| insert.name == effect)
    else {
        return error_line(format_args!("no insert named {effect:?} is in the plan"));
    };

    let is_bypass = control == "bypass";
    if is_bypass {
        let bypass = match value_to_bool(value) {
            Ok(bypass) => bypass,
            Err(message) => return error_line(message),
        };
        if let Some(insert) = engine.inserts.inserts.get_mut(index) {
            insert.bypass = bypass;
        }
    } else {
        let number = match value_to_i64(value) {
            Ok(number) => number,
            Err(message) => return error_line(format_args!("param value: {message}")),
        };
        if let Some(insert) = engine.inserts.inserts.get_mut(index) {
            insert.controls.insert(control.to_string(), number);
        }
    }

    // Repair is what clamps the new value; it never drops a known effect.
    let repair = engine.inserts.repair();
    let changed = engine.inserts.inserts.get(index).cloned();

    // A param changes the chain, not the source or the sinks: only the pipeline
    // generation moves, so the worker rebuilds the chain and keeps its sinks.
    {
        let mut inner = lock(&engine.shared);
        inner.video_plan = engine.inserts.clone();
        inner.pipeline_generation += 1;
    }

    match changed {
        Some(insert) => json!({
            "ok": 1,
            "effect": &insert.name,
            "control": control,
            "value": insert.controls.get(control).copied(),
            "bypass": insert.bypass,
            "repair": repair.to_string(),
        })
        .to_string(),
        None => error_line(format_args!("no insert named {effect:?} is in the plan")),
    }
}

// --- parsing the wire form --------------------------------------------------

/// Parse the `source` object, probing a file source for any missing shape.
///
/// `max_height` is the plan's program cap, already ignored when the plan has
/// geometry. It applies to the ffmpeg file source only: that is the source
/// whose decode pipeline can scale before the RGBA pipe. `max_fps` is the
/// frame-rate cap, already ignored when the plan owns the timeline.
fn parse_source(
    plan: &Map<String, Value>,
    max_height: Option<u32>,
    max_fps: Option<u32>,
    publish: &PublishCatalog,
) -> Result<SourceSpec, String> {
    let source = plan
        .get("source")
        .and_then(Value::as_object)
        .ok_or("plan needs a \"source\" object")?;
    let kind = source
        .get("kind")
        .and_then(Value::as_str)
        .unwrap_or("ffmpeg");
    match kind {
        "test" => {
            let width = optional_u32(source, "width")?.unwrap_or(320);
            let height = optional_u32(source, "height")?.unwrap_or(240);
            let fps = optional_fps(source)?.unwrap_or(FrameRate::hz(30));
            // No `frames` means open-ended: a bare `{kind:"test"}` preview
            // (Studio's default) must keep producing frames until stopped,
            // not hit EOF after a second. A caller that wants a finite
            // pattern says how many frames it wants.
            let frames = optional_u64(source, "frames")?;
            validate_dimensions(width, height)?;
            Ok(SourceSpec::Test {
                width,
                height,
                fps,
                frames,
            })
        }
        "ffmpeg" => resolve_ffmpeg(source, max_height, max_fps),
        "gst" => resolve_gst(source),
        "camera" => resolve_camera(source),
        "publish" => {
            let id = source
                .get("id")
                .and_then(Value::as_str)
                .ok_or("a publish source needs an \"id\" string")?;
            validate_publish_id(id)?;
            let config = publish.get(id).ok_or_else(|| {
                format!("unknown publish source {id:?}; name it in the plan's \"sources\"")
            })?;
            // The catalog was validated when the plan named it; re-check the
            // copied shape here too, so a catalog built any other way cannot
            // smuggle oversized dimensions into a source.
            validate_dimensions(config.width, config.height)?;
            Ok(SourceSpec::Publish {
                id: id.to_string(),
                width: config.width,
                height: config.height,
                fps: config.fps,
            })
        }
        other => Err(format!(
            "unknown source kind {other:?}; expected \"ffmpeg\", \"gst\", \"test\", \"publish\" or \"camera\""
        )),
    }
}

/// Resolve an ffmpeg source, probing only the fields the caller left out.
///
/// A `max_height` or `max_fps` cap always costs one probe, because the file's
/// own shape is what the cap is computed from. When both are present the same
/// probe supplies both the capped size and the capped rate.
fn resolve_ffmpeg(
    source: &Map<String, Value>,
    max_height: Option<u32>,
    max_fps: Option<u32>,
) -> Result<SourceSpec, String> {
    let path = required_path(source)?;
    if max_height.is_some() || max_fps.is_some() {
        let info = FfmpegSource::probe(&path).map_err(|error| error.to_string())?;
        let requested = optional_fps(source)?.unwrap_or(info.fps);
        let fps = match max_fps {
            Some(cap) => requested.capped(FrameRate::hz(cap)),
            None => requested,
        };
        let (width, height) = match max_height {
            Some(cap) => capped_dimensions(info.width, info.height, cap),
            None => (info.width, info.height),
        };
        validate_dimensions(width, height)?;
        let scale = (width, height) != (info.width, info.height);
        return Ok(SourceSpec::Ffmpeg {
            path,
            width,
            height,
            fps,
            max_height,
            max_fps,
            scale,
        });
    }
    let (width, height, fps) = resolve_shape(
        optional_u32(source, "width")?,
        optional_u32(source, "height")?,
        optional_fps(source)?,
        || FfmpegSource::probe(&path).map_err(|error| error.to_string()),
    )?;
    validate_dimensions(width, height)?;
    Ok(SourceSpec::Ffmpeg {
        path,
        width,
        height,
        fps,
        max_height: None,
        max_fps: None,
        scale: false,
    })
}

/// The plan's optional program-height cap.
///
/// Zero is refused rather than ignored: a caller that meant "no cap" leaves
/// the field out.
fn parse_max_height(plan: &Map<String, Value>) -> Result<Option<u32>, String> {
    match optional_u32(plan, "max_height")? {
        Some(0) => Err("\"max_height\" must be a positive integer".to_string()),
        cap => Ok(cap),
    }
}

/// The plan's optional frame-rate cap.
///
/// Zero is refused rather than read as "no cap": a caller that meant no cap
/// leaves the field out.
fn parse_max_fps(plan: &Map<String, Value>) -> Result<Option<u32>, String> {
    match optional_u32(plan, "max_fps")? {
        Some(0) => Err("\"max_fps\" must be a positive integer".to_string()),
        cap => Ok(cap),
    }
}

/// The plan's optional wall-clock read-ahead, in milliseconds.
///
/// A stream sink's viewer can only ride out an upstream stall with picture it
/// already has, so a Music plan asks the worker to run this far ahead of the
/// wall clock. A bounded value keeps one plan from buffering a whole film; the
/// browser's own ceiling (`MUSIC_MSE_BUFFER_MAX`) is the other bound.
const MAX_READAHEAD_MS: u64 = 12_000;

fn parse_readahead_ms(plan: &Map<String, Value>) -> Result<u64, String> {
    let number = match plan.get("readahead_ms") {
        None | Some(Value::Null) => return Ok(0),
        Some(Value::Number(number)) => number,
        Some(_) => return Err("plan \"readahead_ms\" must be a non-negative integer".to_string()),
    };
    let millis = number
        .as_f64()
        .filter(|millis| millis.is_finite() && *millis >= 0.0)
        .ok_or_else(|| "plan \"readahead_ms\" must be a non-negative integer".to_string())?;
    Ok((millis.round() as u64).min(MAX_READAHEAD_MS))
}

/// Resolve a live V4L2 camera source. The device must be a node under /dev/
/// (for example `/dev/video0`); the caller names the capture mode and the
/// engine refuses a relative or non-device path before ffmpeg is spawned.
fn resolve_camera(source: &Map<String, Value>) -> Result<SourceSpec, String> {
    let device = match source.get("device") {
        Some(Value::String(text)) => text.trim().to_string(),
        Some(Value::Null) | None => "/dev/video0".to_string(),
        Some(_) => return Err("camera \"device\" must be a string path".to_string()),
    };
    if device.is_empty() || device.len() > 4096 {
        return Err("camera \"device\" must be a bounded device path".to_string());
    }
    if device.chars().any(char::is_control) {
        return Err("camera \"device\" contains a control character".to_string());
    }
    let path = PathBuf::from(&device);
    if !path.starts_with("/dev/") {
        return Err("camera \"device\" must name a device under /dev/ (for example /dev/video0)".to_string());
    }
    let width = optional_u32(source, "width")?.unwrap_or(1280);
    let height = optional_u32(source, "height")?.unwrap_or(720);
    validate_dimensions(width, height)?;
    let fps = optional_fps(source)?.unwrap_or(FrameRate::hz(15));
    Ok(SourceSpec::Camera {
        device: path,
        width,
        height,
        fps,
    })
}

/// Enumerate the machine's V4L2 capture nodes for the Studio camera picker.
///
/// A non-Linux machine answers `supported: false` with an empty list so the
/// caller falls back to the browser camera path; a missing /dev entry is an
/// empty list, not an error.
fn cameras_command(hub: &CameraHub) -> String {
    let mut cameras: Vec<Value> = Vec::new();
    #[cfg(target_os = "linux")]
    {
        if let Ok(entries) = fs::read_dir("/dev") {
            let mut found: Vec<(u32, String)> = Vec::new();
            for entry in entries.flatten() {
                let name = entry.file_name();
                let name = name.to_string_lossy();
                let Some(rest) = name.strip_prefix("video") else {
                    continue;
                };
                let Ok(index) = rest.parse::<u32>() else {
                    continue;
                };
                let label = fs::read_to_string(format!("/sys/class/video4linux/{name}/name"))
                    .unwrap_or_default()
                    .trim()
                    .to_string();
                found.push((index, label));
            }
            found.sort_by_key(|(index, _)| *index);
            for (index, label) in found {
                cameras.push(json!({
                    "path": format!("/dev/video{index}"),
                    "name": label,
                    "index": index,
                }));
            }
        }
    }
    let active: Vec<Value> = hub
        .active()
        .into_iter()
        .map(|capture| {
            json!({
                "device": capture.device.to_string_lossy(),
                "width": capture.width,
                "height": capture.height,
                "fps": {
                    "numerator": capture.fps.numerator,
                    "denominator": capture.fps.denominator,
                    "value": capture.fps.as_f64(),
                },
                "subscribers": capture.subscribers,
            })
        })
        .collect();
    json!({
        "ok": 1,
        "supported": cfg!(target_os = "linux"),
        "cameras": cameras,
        "active": active,
    })
    .to_string()
}

/// Parse the camera configuration a `vision_start` request names. The source
/// object is the same shape a plan's camera source uses (`device`, `width`,
/// `height`, `fps`); a bare `test` or other kind is refused here rather than
/// opening a camera by accident.
fn vision_config_from(object: &Map<String, Value>) -> Result<VisionConfig, String> {
    let source = match object.get("source") {
        Some(Value::Object(map)) => map,
        Some(_) => return Err("vision \"source\" must be an object".to_string()),
        None => object,
    };
    if let Some(kind) = source.get("kind").and_then(Value::as_str) {
        if kind != "camera" {
            return Err(format!(
                "the vision source must be a camera, not {kind:?}"
            ));
        }
    }
    let model_dir = match object.get("model_dir").or_else(|| source.get("model_dir")) {
        None | Some(Value::Null) => std::env::var_os("JAWNOS_VISION_MODEL_DIR")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from),
        Some(Value::String(text)) => {
            let trimmed = text.trim();
            if trimmed.is_empty() {
                None
            } else {
                let path = PathBuf::from(trimmed);
                if !path.is_absolute() {
                    return Err("vision \"model_dir\" must be an absolute path".to_string());
                }
                Some(path)
            }
        }
        Some(_) => return Err("vision \"model_dir\" must be a string path".to_string()),
    };
    match resolve_camera(source)? {
        SourceSpec::Camera {
            device,
            width,
            height,
            fps,
        } => Ok(VisionConfig {
            device,
            width,
            height,
            fps,
            model_dir,
        }),
        other => Err(format!(
            "the vision source is not a camera: {}",
            other.display_name()
        )),
    }
}

fn vision_status_json(status: Option<&VisionStatus>) -> Value {
    match status {
        Some(status) => json!({
            "running": status.running,
            "device": status.device.to_string_lossy(),
            "width": status.width,
            "height": status.height,
            "fps": {
                "numerator": status.fps.numerator,
                "denominator": status.fps.denominator,
                "value": status.fps.as_f64(),
            },
            "frames": status.frames,
            "motion_frames": status.motion_frames,
            "motion": status.motion,
            "hand_hold": status.hand_hold,
            "error": status.error,
            "model_dir": status.model_dir.as_ref().map(|path| path.to_string_lossy().into_owned()),
            "tflite": status.tflite,
            "hands": status.hands,
            "gesture": status.gesture,
            "gesture_score": status.gesture_score,
            "hand_landmarks": status.hand_landmarks,
            "hand_sample": status.hand_sample,
            "models": status.models,
            "model_error": status.model_error,
            "face": status.face,
            "face_presence": status.face_presence,
            "face_features": status.face_features.as_ref().map(|features| json!({
                "rect": features.rect,
                "eyes": features.eyes,
                "iris": features.iris,
                "nose": features.nose,
                "mouth": features.mouth,
                "mouth_open": features.mouth_open,
                "mouth_raise": features.mouth_raise,
            })),
            "face_gaze": status.face_gaze.as_ref().map(|gaze| json!({
                "ex": gaze.ex,
                "ey": gaze.ey,
                "yaw": gaze.yaw,
                "pitch": gaze.pitch,
                "scale": gaze.scale,
            })),
            "face_models": status.face_models,
            "face_error": status.face_error,
            "face_sample": status.face_sample,
        }),
        None => json!({"running": false}),
    }
}

fn vision_start_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    if let Some(worker) = engine.vision.as_ref() {
        if worker.status().running {
            return error_line("the vision camera is already running");
        }
    }
    engine.vision = None;
    let mut config = match vision_config_from(object) {
        Ok(config) => config,
        Err(message) => return error_line(message),
    };
    if let Some((width, height, fps)) = active_camera_mode(&engine.cameras, &config.device) {
        config.width = width;
        config.height = height;
        config.fps = fps;
    }
    let worker = match VisionWorker::start(engine.cameras.clone(), config) {
        Ok(worker) => worker,
        Err(message) => return error_line(message),
    };
    let status = worker.status();
    engine.vision = Some(worker);
    json!({
        "ok": 1,
        "vision": vision_status_json(Some(&status)),
    })
    .to_string()
}

fn vision_stop_command(engine: &mut Engine) -> String {
    if let Some(worker) = engine.vision.take() {
        worker.stop();
    }
    json!({
        "ok": 1,
        "vision": vision_status_json(None),
    })
    .to_string()
}

fn vision_status_command(engine: &Engine) -> String {
    let status = engine.vision.as_ref().map(|worker| worker.status());
    json!({
        "ok": 1,
        "vision": vision_status_json(status.as_ref()),
    })
    .to_string()
}

/// One packed RGBA frame for the page's browser face check while the engine
/// owns the camera.
fn vision_hold_command(engine: &Engine, object: &Map<String, Value>) -> String {
    let Some(worker) = engine.vision.as_ref() else {
        return error_line("the vision camera is not running");
    };
    let ms = match object.get("ms") {
        None | Some(Value::Null) => 0u64,
        Some(Value::Number(number)) => match number.as_u64() {
            Some(ms) if ms <= VISION_HAND_HOLD_MAX_MS => ms,
            _ => {
                return error_line(format_args!(
                    "vision hold \"ms\" must be 0 to {VISION_HAND_HOLD_MAX_MS} milliseconds"
                ))
            }
        },
        Some(_) => return error_line("vision hold \"ms\" must be a whole number of milliseconds"),
    };
    worker.hold_hands(ms);
    let status = worker.status();
    json!({
        "ok": 1,
        "vision": vision_status_json(Some(&status)),
    })
    .to_string()
}

fn vision_frame_command(engine: &Engine) -> String {
    let Some(worker) = engine.vision.as_ref() else {
        return error_line("the vision camera is not running");
    };
    match worker.snapshot(Duration::from_millis(2500)) {
        Ok(frame) => json!({
            "ok": 1,
            "width": frame.width,
            "height": frame.height,
            "format": "rgba",
            "b64": base64_encode(&frame.data),
        })
        .to_string(),
        Err(message) => error_line(message),
    }
}

/// The most browser camera streams one engine keeps open at once.
const MAX_CAMERA_WATCHES: usize = 8;

fn camera_watch_id(object: &Map<String, Value>) -> Result<String, String> {
    let id = match object.get("id") {
        Some(Value::String(text)) => text.trim(),
        _ => "",
    };
    if id.is_empty()
        || id.len() > 64
        || !id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '-' | '.' | ':'))
    {
        return Err(
            "camera watch \"id\" must be 1..64 characters of letters, digits, _ - . :"
                .to_string(),
        );
    }
    Ok(id.to_string())
}

/// Parse the camera a watch names: the same `source` shape a camera plan uses
/// (`device`, `width`, `height`, `fps`); a non-camera kind is refused here.
fn camera_watch_config_from(object: &Map<String, Value>) -> Result<CameraWatchConfig, String> {
    let source = match object.get("source") {
        Some(Value::Object(map)) => map,
        Some(_) => return Err("camera watch \"source\" must be an object".to_string()),
        None => object,
    };
    if let Some(kind) = source.get("kind").and_then(Value::as_str) {
        if kind != "camera" {
            return Err(format!("the camera watch source must be a camera, not {kind:?}"));
        }
    }
    let format = match source.get("format") {
        None | Some(Value::Null) => CameraWatchFormat::Jvid,
        Some(Value::String(name)) => CameraWatchFormat::from_wire(name).ok_or_else(|| {
            format!("camera watch \"format\" must be \"jvid\" or \"mjpeg\", not {name:?}")
        })?,
        Some(_) => return Err("camera watch \"format\" must be a string".to_string()),
    };
    match resolve_camera(source)? {
        SourceSpec::Camera {
            device,
            width,
            height,
            fps,
        } => Ok(CameraWatchConfig {
            device,
            width,
            height,
            fps,
            format,
        }),
        other => Err(format!(
            "the camera watch source is not a camera: {}",
            other.display_name()
        )),
    }
}

fn camera_watch_json(id: &str, status: &CameraWatchStatus) -> Value {
    json!({
        "id": id,
        "running": status.running,
        "device": status.device.to_string_lossy(),
        "width": status.width,
        "height": status.height,
        "fps": {
            "numerator": status.fps.numerator,
            "denominator": status.fps.denominator,
            "value": status.fps.as_f64(),
        },
        "port": status.port,
        "format": status.format.as_str(),
        "frames": status.frames,
        "error": status.error,
    })
}

fn camera_watch_start_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let id = match camera_watch_id(object) {
        Ok(id) => id,
        Err(message) => return error_line(message),
    };
    let mut config = match camera_watch_config_from(object) {
        Ok(config) => config,
        Err(message) => return error_line(message),
    };
    if let Some(existing) = engine.camera_watches.get(&id) {
        let status = existing.status();
        if status.running && status.device == config.device {
            return json!({
                "ok": 1,
                "watch": camera_watch_json(&id, &status),
                "existing": true,
            })
            .to_string();
        }
    }
    engine.camera_watches.remove(&id);
    if engine.camera_watches.len() >= MAX_CAMERA_WATCHES {
        return error_line("too many camera watches are open");
    }
    if let Some((width, height, fps)) = active_camera_mode(&engine.cameras, &config.device) {
        config.width = width;
        config.height = height;
        config.fps = fps;
    }
    match CameraWatch::start(engine.cameras.clone(), config) {
        Ok(watch) => {
            let status = watch.status();
            engine.camera_watches.insert(id.clone(), watch);
            json!({
                "ok": 1,
                "watch": camera_watch_json(&id, &status),
            })
            .to_string()
        }
        Err(message) => error_line(message),
    }
}

fn camera_watch_stop_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    if object.get("all").and_then(Value::as_bool).unwrap_or(false) {
        let count = engine.camera_watches.len();
        engine.camera_watches.clear();
        return json!({"ok": 1, "stopped": count}).to_string();
    }
    let id = match camera_watch_id(object) {
        Ok(id) => id,
        Err(message) => return error_line(message),
    };
    let stopped = engine.camera_watches.remove(&id).is_some();
    json!({"ok": 1, "stopped": if stopped { 1 } else { 0 }}).to_string()
}

fn camera_watch_status_command(engine: &Engine) -> String {
    let watches: Vec<Value> = engine
        .camera_watches
        .iter()
        .map(|(id, watch)| camera_watch_json(id, &watch.status()))
        .collect();
    json!({"ok": 1, "watches": watches}).to_string()
}

fn base64_encode(bytes: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((bytes.len() + 2) / 3) * 4);
    for chunk in bytes.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = chunk.get(1).copied().unwrap_or(0) as u32;
        let b2 = chunk.get(2).copied().unwrap_or(0) as u32;
        let packed = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((packed >> 18) & 63) as usize] as char);
        out.push(TABLE[((packed >> 12) & 63) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((packed >> 6) & 63) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(packed & 63) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

/// Resolve a GStreamer source, or explain the missing feature.
#[cfg(feature = "gst")]
fn resolve_gst(source: &Map<String, Value>) -> Result<SourceSpec, String> {
    let path = required_path(source)?;
    let (width, height, fps) = resolve_shape(
        optional_u32(source, "width")?,
        optional_u32(source, "height")?,
        optional_fps(source)?,
        || GstSource::probe(&path).map_err(|error| error.to_string()),
    )?;
    validate_dimensions(width, height)?;
    Ok(SourceSpec::Gst {
        path,
        width,
        height,
        fps,
    })
}

/// Resolve a GStreamer source when the feature is off.
#[cfg(not(feature = "gst"))]
fn resolve_gst(_source: &Map<String, Value>) -> Result<SourceSpec, String> {
    Err(
        "the \"gst\" source needs this engine built with the gst feature; use \"ffmpeg\" instead"
            .to_string(),
    )
}

/// Fill any missing shape from one probe of the file.
///
/// All three present means `new` gets exactly what the caller asked for and no
/// probe is spent; anything missing costs one probe and is filled from it.
fn resolve_shape(
    width: Option<u32>,
    height: Option<u32>,
    fps: Option<FrameRate>,
    probe: impl FnOnce() -> Result<crate::SourceInfo, String>,
) -> Result<(u32, u32, FrameRate), String> {
    match (width, height, fps) {
        (Some(width), Some(height), Some(fps)) => Ok((width, height, fps)),
        (width, height, fps) => {
            let info = probe()?;
            Ok((
                width.unwrap_or(info.width),
                height.unwrap_or(info.height),
                fps.unwrap_or(info.fps),
            ))
        }
    }
}

/// Parse the `inserts` array into a plan, without repairing it.
fn parse_inserts(plan: &Map<String, Value>) -> Result<VideoPlan, String> {
    let Some(value) = plan.get("inserts") else {
        return Ok(VideoPlan::new());
    };
    let array = value.as_array().ok_or("\"inserts\" must be an array")?;
    let mut inserts = Vec::with_capacity(array.len());
    for item in array {
        let object = item.as_object().ok_or("each insert must be an object")?;
        let name = object
            .get("name")
            .and_then(Value::as_str)
            .ok_or("each insert needs a \"name\" string")?;
        let mut insert = Insert::new(name);
        if let Some(value) = object.get("bypass") {
            insert.bypass = value_to_bool(value)?;
        }
        if let Some(controls) = object.get("controls") {
            let controls = controls
                .as_object()
                .ok_or("insert \"controls\" must be an object")?;
            for (control, value) in controls {
                insert
                    .controls
                    .insert(control.clone(), value_to_i64(value)?);
            }
        }
        // Only `lut` reads a file today. The path is resolved when the
        // pipeline is rebuilt, not per frame; a bad path falls back to the
        // insert's preset look rather than failing the whole plan.
        if let Some(file) = object.get("file") {
            let file = file
                .as_str()
                .ok_or("insert \"file\" must be a string path")?;
            if !file.is_empty() {
                insert.source = Some(file.to_string());
            }
        }
        inserts.push(insert);
    }
    Ok(VideoPlan::with_inserts(inserts))
}

/// The longest publish id the wire accepts.
const MAX_PUBLISH_ID: usize = 128;

/// Reject an id that is empty, oversized or carries a control character.
fn validate_publish_id(id: &str) -> Result<(), String> {
    if id.is_empty() || id.len() > MAX_PUBLISH_ID {
        return Err(format!(
            "a publish source id must be 1..={MAX_PUBLISH_ID} bytes"
        ));
    }
    if id.chars().any(char::is_control) {
        return Err(format!(
            "publish source id {id:?} contains a control character"
        ));
    }
    Ok(())
}

/// Parse the plan's `sources` map into one configuration per published camera.
///
/// Each entry carries its own `inserts` and `geometry`; they are repaired and
/// their geometry validated exactly like the program chain. Binding the
/// listeners is the caller's next step, so a refused plan binds nothing.
fn parse_publish_sources(plan: &Map<String, Value>) -> Result<PublishCatalog, String> {
    let Some(value) = plan.get("sources") else {
        return Ok(PublishCatalog::new());
    };
    if value.is_null() {
        return Ok(PublishCatalog::new());
    }
    let sources = value.as_object().ok_or("\"sources\" must be an object")?;
    let mut catalog = PublishCatalog::new();
    for (id, entry) in sources {
        validate_publish_id(id)?;
        let object = entry
            .as_object()
            .ok_or_else(|| format!("publish source {id:?} must be an object"))?;
        let kind = object
            .get("kind")
            .and_then(Value::as_str)
            .unwrap_or("publish");
        if kind != "publish" {
            return Err(format!(
                "publish source {id:?} has kind {kind:?}; expected \"publish\""
            ));
        }
        let width = optional_u32(object, "width")?
            .ok_or_else(|| format!("publish source {id:?} needs a \"width\""))?;
        let height = optional_u32(object, "height")?
            .ok_or_else(|| format!("publish source {id:?} needs a \"height\""))?;
        let fps = optional_fps(object)?.unwrap_or(FrameRate::hz(30));
        let mut source_plan = parse_inserts(object)?;
        source_plan.geometry = parse_geometry(object)?;
        source_plan.repair();
        if let Some(geometry) = &source_plan.geometry {
            if let Err(error) = geometry.output_dimensions(width, height) {
                return Err(format!(
                    "publish source {id:?} geometry is invalid: {error}"
                ));
            }
        }
        let config = PublishConfig {
            width,
            height,
            fps,
            plan: source_plan,
        };
        // Validate the built config itself, so every catalog entry carries a
        // bounded shape before a listener or a source is built from it.
        validate_dimensions(config.width, config.height)
            .map_err(|error| format!("publish source {id:?}: {error}"))?;
        catalog.insert(id.clone(), config)?;
    }
    Ok(catalog)
}

/// Parse the optional `geometry` object into its ordered ops.
fn parse_geometry(plan: &Map<String, Value>) -> Result<Option<GeometryPlan>, String> {
    let Some(value) = plan.get("geometry") else {
        return Ok(None);
    };
    if value.is_null() {
        return Ok(None);
    }
    let object = value.as_object().ok_or("\"geometry\" must be an object")?;
    let array = object
        .get("ops")
        .and_then(Value::as_array)
        .ok_or("geometry needs an \"ops\" array")?;
    if array.is_empty() {
        return Ok(None);
    }

    let mut ops = Vec::with_capacity(array.len());
    for item in array {
        let object = item
            .as_object()
            .ok_or("each geometry op must be an object")?;
        let name = object
            .get("name")
            .and_then(Value::as_str)
            .ok_or("each geometry op needs a \"name\" string")?;
        let empty = Map::new();
        let controls = match object.get("controls") {
            Some(value) => value
                .as_object()
                .ok_or("geometry op \"controls\" must be an object")?,
            None => &empty,
        };
        let op = match name {
            "crop" => {
                let width = control_i64(controls, "width", 0)?;
                let height = control_i64(controls, "height", 0)?;
                if width <= 0 || height <= 0 {
                    return Err("crop needs a positive \"width\" and \"height\"".to_string());
                }
                GeometryOp::Crop {
                    x: clamp_u32(control_i64(controls, "x", 0)?),
                    y: clamp_u32(control_i64(controls, "y", 0)?),
                    width: clamp_u32(width),
                    height: clamp_u32(height),
                }
            }
            "scale" => {
                let width = control_i64(controls, "width", 0)?;
                let height = control_i64(controls, "height", 0)?;
                if width <= 0 || height <= 0 {
                    return Err("scale needs a positive \"width\" and \"height\"".to_string());
                }
                GeometryOp::Scale {
                    width: clamp_u32(width),
                    height: clamp_u32(height),
                    mode: parse_scale_mode(controls)?,
                }
            }
            "rotate" => GeometryOp::Rotate {
                turns: control_i64(controls, "turns", 1)?.rem_euclid(4) as u32,
            },
            other => {
                return Err(format!(
                    "unknown geometry op {other:?}; expected \"crop\", \"scale\" or \"rotate\""
                ))
            }
        };
        ops.push(op);
    }
    Ok(Some(GeometryPlan { ops }))
}

/// Parse the optional `timeline` object into its ordered ops.
fn parse_timeline(plan: &Map<String, Value>) -> Result<Option<TimelinePlan>, String> {
    let Some(value) = plan.get("timeline") else {
        return Ok(None);
    };
    if value.is_null() {
        return Ok(None);
    }
    let object = value.as_object().ok_or("\"timeline\" must be an object")?;
    let array = object
        .get("ops")
        .and_then(Value::as_array)
        .ok_or("timeline needs an \"ops\" array")?;
    if array.is_empty() {
        return Ok(None);
    }

    let mut ops = Vec::with_capacity(array.len());
    for item in array {
        let object = item
            .as_object()
            .ok_or("each timeline op must be an object")?;
        let name = object
            .get("name")
            .and_then(Value::as_str)
            .ok_or("each timeline op needs a \"name\" string")?;
        let empty = Map::new();
        let controls = match object.get("controls") {
            Some(value) => value
                .as_object()
                .ok_or("timeline op \"controls\" must be an object")?,
            None => &empty,
        };
        let op = match name {
            "freeze" => TimelineOp::Freeze {
                frames: clamp_u32(control_i64(controls, "frames", 1)?),
            },
            "crossfade" => TimelineOp::Crossfade {
                duration: clamp_u32(control_i64(controls, "duration", 1)?),
            },
            "wipe" => TimelineOp::Wipe {
                direction: parse_wipe_direction(controls)?,
                feather: clamp_u32(control_i64(controls, "feather", 0)?),
                duration: clamp_u32(control_i64(controls, "duration", 1)?),
            },
            other => {
                return Err(format!(
                    "unknown timeline op {other:?}; expected \"freeze\", \"crossfade\" or \"wipe\""
                ))
            }
        };
        ops.push(op);
    }
    Ok(Some(TimelinePlan { ops }))
}

/// Parse the optional `time` object: `{"speed":50,"mode":"blend"}`.
///
/// A missing object, a `null`, or a speed of 100 is `None`, the identity. The
/// speed is clamped to the plan's range; an unknown mode is an error rather
/// than a silent fallback, because a mistyped interpolation mode would look
/// like a broken pedal.
fn parse_time(plan: &Map<String, Value>) -> Result<Option<TimePlan>, String> {
    let Some(value) = plan.get("time") else {
        return Ok(None);
    };
    if value.is_null() {
        return Ok(None);
    }
    let object = value.as_object().ok_or("\"time\" must be an object")?;
    let speed = match object.get("speed") {
        None | Some(Value::Null) => crate::DEFAULT_SPEED,
        Some(value) => {
            let number = value_to_i64(value)?;
            if !(0..=i64::from(u16::MAX)).contains(&number) {
                return Err("time \"speed\" is out of range".to_string());
            }
            number as u16
        }
    };
    let mode = match object.get("mode") {
        None | Some(Value::Null) => TimeMode::Nearest,
        Some(value) => {
            let name = value.as_str().ok_or("time \"mode\" must be a string")?;
            TimeMode::from_wire(name).ok_or_else(|| {
                format!("unknown time mode {name:?}; expected \"nearest\" or \"blend\"")
            })?
        }
    };
    let time = TimePlan::new(speed, mode);
    if time.is_identity() {
        Ok(None)
    } else {
        Ok(Some(time))
    }
}

/// The `time` stage as JSON, or `null`.
fn time_json(plan: &VideoPlan) -> Value {
    match plan.time {
        Some(time) => json!({"speed": time.speed, "mode": time.mode.as_str()}),
        None => Value::Null,
    }
}

fn control_i64(controls: &Map<String, Value>, key: &str, default: i64) -> Result<i64, String> {
    match controls.get(key) {
        None | Some(Value::Null) => Ok(default),
        Some(value) => value_to_i64(value).map_err(|_| format!("{key} must be a number")),
    }
}

fn clamp_u32(value: i64) -> u32 {
    value.clamp(0, i64::from(u32::MAX)) as u32
}

fn parse_scale_mode(controls: &Map<String, Value>) -> Result<ScaleMode, String> {
    match controls.get("mode") {
        None | Some(Value::Null) => Ok(ScaleMode::Fit),
        Some(Value::String(name)) => ScaleMode::from_wire(name).ok_or_else(|| {
            format!("unknown scale mode {name:?}; expected \"fit\", \"fill\" or \"stretch\"")
        }),
        Some(value) => {
            let number = value_to_i64(value)?;
            ScaleMode::from_control(number)
                .ok_or_else(|| "scale mode must be 0 (fit), 1 (fill) or 2 (stretch)".to_string())
        }
    }
}

fn parse_wipe_direction(controls: &Map<String, Value>) -> Result<WipeDirection, String> {
    match controls.get("direction") {
        None | Some(Value::Null) => Ok(WipeDirection::Left),
        Some(Value::String(name)) => WipeDirection::from_wire(name).ok_or_else(|| {
            format!(
                "unknown wipe direction {name:?}; expected \"left\", \"right\", \"up\" or \"down\""
            )
        }),
        Some(value) => {
            let number = value_to_i64(value)?;
            WipeDirection::from_control(number).ok_or_else(|| {
                "wipe direction must be 0 (left), 1 (right), 2 (up) or 3 (down)".to_string()
            })
        }
    }
}

/// Validate a broadcast quality profile. `q` is ffmpeg's `-q:v` (1 best, 31
/// worst); `height` is an even cap that is never used to upscale.
fn validate_broadcast_profile(profile: &BroadcastProfile) -> Result<(), String> {
    if !(1..=31).contains(&profile.q) {
        return Err("broadcast quality must be 1 (best) to 31 (worst)".to_string());
    }
    if profile.height < 2 || profile.height > 4320 || profile.height % 2 != 0 {
        return Err("broadcast height must be an even number from 2 to 4320".to_string());
    }
    Ok(())
}

/// Parse a broadcast quality profile from `profile` (a tier name) and/or
/// explicit `quality`/`q` and `height`. An absent object is today's `q5`/720.
fn parse_broadcast_profile(object: &Map<String, Value>) -> Result<BroadcastProfile, String> {
    let mut profile = match object.get("profile") {
        None | Some(Value::Null) => BroadcastProfile::default(),
        Some(Value::String(name)) => BroadcastProfile::from_name(name).ok_or_else(|| {
            format!(
                "unknown broadcast profile {name:?}; expected \"high\", \"medium\", \"low\" or \"lowest\""
            )
        })?,
        Some(other) => {
            return Err(format!(
                "unknown broadcast profile \"{other}\"; expected \"high\", \"medium\", \"low\" or \"lowest\""
            ))
        }
    };
    let quality = optional_u32(object, "quality")?.or(optional_u32(object, "q")?);
    if let Some(q) = quality {
        profile.q = q;
    }
    if let Some(height) = optional_u32(object, "height")? {
        profile.height = height;
    }
    validate_broadcast_profile(&profile)?;
    Ok(profile)
}

/// Parse the `sinks` array, defaulting to one loopback preview.
fn parse_sinks(plan: &Map<String, Value>) -> Result<Vec<SinkSpec>, String> {
    let Some(value) = plan.get("sinks") else {
        return Ok(vec![SinkSpec::Preview { port: 0 }]);
    };
    let array = value.as_array().ok_or("\"sinks\" must be an array")?;
    if array.is_empty() {
        return Ok(vec![SinkSpec::Preview { port: 0 }]);
    }
    let mut sinks = Vec::with_capacity(array.len());
    for item in array {
        let object = item.as_object().ok_or("each sink must be an object")?;
        let kind = object
            .get("kind")
            .and_then(Value::as_str)
            .unwrap_or("preview");
        match kind {
            "preview" => {
                let port = optional_u32(object, "port")?.unwrap_or(0);
                let port = u16::try_from(port)
                    .map_err(|_| "preview port is out of range".to_string())?;
                sinks.push(SinkSpec::Preview { port });
            }
            "broadcast" => {
                let port = optional_u32(object, "port")?.unwrap_or(0);
                let port = u16::try_from(port)
                    .map_err(|_| "broadcast port is out of range".to_string())?;
                let format = match object.get("format") {
                    None => BroadcastFormat::Jvid,
                    Some(Value::String(name)) => BroadcastFormat::from_wire(name).ok_or_else(|| {
                        format!(
                            "unknown broadcast format \"{name}\"; expected \"jvid\" or \"mjpeg\""
                        )
                    })?,
                    Some(other) => {
                        return Err(format!(
                            "unknown broadcast format \"{other}\"; expected \"jvid\" or \"mjpeg\""
                        ))
                    }
                };
                let profile = parse_broadcast_profile(object)?;
                sinks.push(SinkSpec::Broadcast {
                    port,
                    format,
                    profile,
                });
            }
            "stream" => {
                let port = optional_u32(object, "port")?.unwrap_or(0);
                let port = u16::try_from(port)
                    .map_err(|_| "stream port is out of range".to_string())?;
                let format = match object.get("format") {
                    None => StreamFormat::Fmp4,
                    Some(Value::String(name)) => StreamFormat::from_wire(name).ok_or_else(|| {
                        format!(
                            "unknown stream format \"{name}\"; expected \"fmp4\" or \"webm\""
                        )
                    })?,
                    Some(other) => {
                        return Err(format!(
                            "unknown stream format \"{other}\"; expected \"fmp4\" or \"webm\""
                        ))
                    }
                };
                let audio_filter = match object.get("audio_filter") {
                    None | Some(Value::Null) => None,
                    Some(Value::String(filter)) if filter.len() <= 2048 => {
                        Some(filter.clone())
                    }
                    _ => {
                        return Err(
                            "stream \"audio_filter\" must be a string under 2 KB".to_string()
                        )
                    }
                };
                sinks.push(SinkSpec::Stream {
                    port,
                    format,
                    audio_filter,
                });
            }
            "png" => {
                let dir = object
                    .get("dir")
                    .and_then(Value::as_str)
                    .filter(|dir| !dir.is_empty())
                    .ok_or("the png sink needs a non-empty \"dir\"")?;
                let prefix = object
                    .get("prefix")
                    .and_then(Value::as_str)
                    .unwrap_or("frame");
                sinks.push(SinkSpec::Png {
                    dir: PathBuf::from(dir),
                    prefix: prefix.to_string(),
                });
            }
            other => {
                return Err(format!(
                    "unknown sink kind {other:?}; expected \"preview\", \"png\", \"broadcast\" or \"stream\""
                ))
            }
        }
    }
    Ok(sinks)
}

/// Parse the optional `transition` object; absent or `kind:"cut"` is a cut.
fn parse_transition(object: &Map<String, Value>) -> Result<SwitchTransition, String> {
    let Some(value) = object.get("transition") else {
        return Ok(SwitchTransition::cut());
    };
    if value.is_null() {
        return Ok(SwitchTransition::cut());
    }
    let transition = value
        .as_object()
        .ok_or("\"transition\" must be an object")?;
    let kind = match transition.get("kind").and_then(Value::as_str) {
        None => TransitionKind::Cut,
        Some(name) => TransitionKind::from_wire(name).ok_or_else(|| {
            format!(
                "unknown transition kind {name:?}; expected \"cut\", \"fade\", \"blend\" or \"wipe\""
            )
        })?,
    };
    Ok(SwitchTransition {
        kind,
        duration_ms: optional_u32(transition, "duration_ms")?,
        duration_frames: optional_u32(transition, "duration")?,
        direction: parse_wipe_direction(transition)?,
        feather: optional_u32(transition, "feather")?.unwrap_or(0),
        mode: match transition.get("mode") {
            None | Some(Value::Null) => BlendMode::Normal,
            Some(value) => {
                let name = value
                    .as_str()
                    .ok_or("transition \"mode\" must be a string")?;
                BlendMode::from_wire(name).ok_or_else(|| {
                    format!(
                        "unknown blend mode {name:?}; expected normal, multiply, screen, overlay, add or difference"
                    )
                })?
            }
        },
    })
}

/// A required non-empty `path`.
fn required_path(object: &Map<String, Value>) -> Result<PathBuf, String> {
    match object.get("path").and_then(Value::as_str) {
        Some(path) if !path.is_empty() => Ok(PathBuf::from(path)),
        _ => Err("the source needs a non-empty \"path\"".to_string()),
    }
}

/// An optional non-negative integer.
fn optional_u32(object: &Map<String, Value>, key: &str) -> Result<Option<u32>, String> {
    match object.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_u64()
            .and_then(|number| u32::try_from(number).ok())
            .map(Some)
            .ok_or_else(|| format!("{key} must be a non-negative integer")),
    }
}

/// An optional signed 32-bit integer, defaulting to zero.
fn optional_i32(object: &Map<String, Value>, key: &str) -> Result<i32, String> {
    match object.get(key) {
        None | Some(Value::Null) => Ok(0),
        Some(value) => {
            let number = value_to_i64(value)?;
            i32::try_from(number).map_err(|_| format!("{key} is out of range"))
        }
    }
}

/// An optional non-negative 64-bit integer.
fn optional_u64(object: &Map<String, Value>, key: &str) -> Result<Option<u64>, String> {
    match object.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(value) => value
            .as_u64()
            .map(Some)
            .ok_or_else(|| format!("{key} must be a non-negative integer")),
    }
}

/// An optional frame rate. A whole number is exact; a decimal keeps three
/// places (`23.976` becomes `23976/1000`), which is enough for the wire.
fn optional_fps(object: &Map<String, Value>) -> Result<Option<FrameRate>, String> {
    let Some(value) = object.get("fps") else {
        return Ok(None);
    };
    if let Some(number) = value.as_u64() {
        let numerator = u32::try_from(number).map_err(|_| "fps is too large".to_string())?;
        if numerator == 0 {
            return Err("fps must be greater than zero".to_string());
        }
        return Ok(Some(FrameRate::hz(numerator)));
    }
    if let Some(number) = value.as_f64() {
        if !(number.is_finite() && number > 0.0) {
            return Err("fps must be greater than zero".to_string());
        }
        let scaled = (number * 1000.0).round();
        if scaled < 1.0 || scaled > f64::from(u32::MAX) {
            return Err("fps is out of range".to_string());
        }
        return Ok(Some(FrameRate::new(scaled as u32, 1000)));
    }
    Err("fps must be a number".to_string())
}

/// Convert a plan or param value to the plan's integer natural unit.
fn value_to_i64(value: &Value) -> Result<i64, String> {
    if let Some(number) = value.as_i64() {
        return Ok(number);
    }
    if let Some(number) = value.as_f64() {
        return Ok(number.round() as i64);
    }
    Err("values must be numbers".to_string())
}

/// Convert a bypass value: a JSON boolean, or `0`/`1`.
fn value_to_bool(value: &Value) -> Result<bool, String> {
    if let Some(flag) = value.as_bool() {
        return Ok(flag);
    }
    if let Some(number) = value.as_i64() {
        return Ok(number != 0);
    }
    if let Some(number) = value.as_f64() {
        return Ok(number != 0.0);
    }
    Err("\"bypass\" must be a boolean or 0/1".to_string())
}

/// The largest width or height a source may name: geometry's own cap.
const MAX_SOURCE_DIMENSION: u32 = 16_384;

/// The most pixels a source frame may carry: 67,108,864 pixels is a 256 MiB
/// RGBA frame at 4 bytes per pixel — already generous, and bounded.
const MAX_SOURCE_PIXELS: u64 = 67_108_864;

/// Reject a zero or oversized dimension before a source is built, so a
/// crafted header or plan cannot force a giant allocation downstream.
fn validate_dimensions(width: u32, height: u32) -> Result<(), String> {
    if width == 0 || height == 0 {
        return Err("the source needs a non-zero width and height".to_string());
    }
    if width > MAX_SOURCE_DIMENSION || height > MAX_SOURCE_DIMENSION {
        return Err(format!(
            "the source width and height must each be at most {MAX_SOURCE_DIMENSION} pixels (got {width}x{height})"
        ));
    }
    let pixels = u64::from(width)
        .checked_mul(u64::from(height))
        .ok_or_else(|| {
            format!("the source dimensions {width}x{height} overflow the pixel limit")
        })?;
    if pixels > MAX_SOURCE_PIXELS {
        return Err(format!(
            "the source is too large: {width}x{height} is {pixels} pixels, over the {MAX_SOURCE_PIXELS} pixel limit"
        ));
    }
    Ok(())
}

// --- reply helpers ----------------------------------------------------------

/// One compact error object.
/// The remote-desktop viewer session commands (`remote_begin` and friends).
///
/// Signaling stays with the page (it relays the offer/answer/ICE over the
/// room socket as it does for a browser peer); these commands feed the
/// engine session strings the page carries. `remote_poll` is the return
/// path: JRC1 JSON events verbatim, pictures base64 and coalesced to the
/// newest frame, so a slow poll cannot queue a backlog of stale screens.
#[cfg(all(feature = "remote", feature = "serve"))]
fn remote_command(engine: &mut Engine, object: &Map<String, Value>, action: &str) -> String {
    use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
    use crate::remote_session::IceServer;
    use crate::RemoteEvent;

    fn no_session() -> String {
        error_line("no remote session is open (remote_begin first)")
    }

    match action {
        "remote_begin" => {
            if engine.remote.is_some() {
                return error_line("a remote session is already open");
            }
            let mut servers: Vec<IceServer> = Vec::new();
            if let Some(list) = object.get("ice_servers").and_then(Value::as_array) {
                for entry in list {
                    let mut urls: Vec<String> = Vec::new();
                    match entry.get("urls") {
                        Some(Value::String(one)) => urls.push(one.clone()),
                        Some(Value::Array(many)) => {
                            urls.extend(many.iter().filter_map(Value::as_str).map(str::to_string));
                        }
                        _ => {}
                    }
                    if urls.is_empty() {
                        continue;
                    }
                    servers.push(IceServer {
                        urls,
                        username: entry.get("username").and_then(Value::as_str).map(str::to_string),
                        credential: entry
                            .get("credential")
                            .and_then(Value::as_str)
                            .map(str::to_string),
                    });
                }
            }
            match crate::RemoteHost::begin(servers) {
                Ok((host, offer)) => {
                    engine.remote = Some(host);
                    json!({ "ok": 1, "offer": offer }).to_string()
                }
                Err(error) => error_line(error),
            }
        }
        "remote_answer" => {
            let Some(host) = &engine.remote else {
                return no_session();
            };
            let Some(sdp) = object.get("sdp").and_then(Value::as_str) else {
                return error_line("remote_answer needs an \"sdp\" string");
            };
            match host.answer(sdp) {
                Ok(()) => json!({ "ok": 1 }).to_string(),
                Err(error) => error_line(error),
            }
        }
        "remote_ice" => {
            let Some(host) = &engine.remote else {
                return no_session();
            };
            let Some(candidate) = object.get("candidate").cloned() else {
                return error_line("remote_ice needs a \"candidate\" object");
            };
            match host.remote_candidate(candidate) {
                Ok(()) => json!({ "ok": 1 }).to_string(),
                Err(error) => error_line(error),
            }
        }
        "remote_input" => {
            let Some(host) = &engine.remote else {
                return no_session();
            };
            let Some(message) = object.get("message") else {
                return error_line("remote_input needs a \"message\"");
            };
            let payload = match serde_json::to_vec(message) {
                Ok(payload) => payload,
                Err(error) => return error_line(format!("message does not encode: {error}")),
            };
            match host.send_json(payload) {
                Ok(()) => json!({ "ok": 1 }).to_string(),
                Err(error) => error_line(error),
            }
        }
        "remote_camera" => {
            let Some(host) = &engine.remote else {
                return no_session();
            };
            let Some(text) = object.get("jpeg_b64").and_then(Value::as_str) else {
                return error_line("remote_camera needs a \"jpeg_b64\" string");
            };
            match B64.decode(text) {
                Ok(jpeg) => match host.send_camera(jpeg) {
                    Ok(()) => json!({ "ok": 1 }).to_string(),
                    Err(error) => error_line(error),
                },
                Err(error) => error_line(format!("jpeg_b64 does not decode: {error}")),
            }
        }
        "remote_poll" => {
            let Some(host) = &mut engine.remote else {
                return no_session();
            };
            let (events, closed) = host.poll();
            // Keep only the newest picture: a poller behind a live session
            // wants the current screen, not every frame it missed.
            let last_picture = events.iter().rposition(|e| matches!(e, RemoteEvent::Picture(_)));
            let mut out: Vec<Value> = Vec::new();
            for (index, event) in events.into_iter().enumerate() {
                match event {
                    RemoteEvent::ChannelOpen => out.push(json!({ "type": "open" })),
                    RemoteEvent::Json(text) => out.push(json!({ "type": "json", "text": text })),
                    RemoteEvent::Picture(jpeg) => {
                        if Some(index) == last_picture {
                            out.push(json!({ "type": "picture", "jpeg_b64": B64.encode(jpeg) }));
                        }
                    }
                    RemoteEvent::Candidate(text) => {
                        let candidate: Value = serde_json::from_str(&text)
                            .unwrap_or(Value::String(text));
                        out.push(json!({ "type": "candidate", "candidate": candidate }));
                    }
                    RemoteEvent::Closed(reason) => {
                        out.push(json!({ "type": "closed", "reason": reason }));
                    }
                }
            }
            json!({ "ok": 1, "events": out, "closed": closed }).to_string()
        }
        "remote_close" => {
            engine.remote = None;
            json!({ "ok": 1 }).to_string()
        }
        other => error_line(format_args!("unknown remote action {other:?}")),
    }
}

#[cfg(not(all(feature = "remote", feature = "serve")))]
fn remote_command(_engine: &mut Engine, _object: &Map<String, Value>, _action: &str) -> String {
    error_line(
        "the video engine was built without the remote feature \
         (rebuild with --features serve,remote)",
    )
}

fn error_line(message: impl std::fmt::Display) -> String {
    json!({ "ok": 0, "error": message.to_string() }).to_string()
}

/// The inserts, with their controls, as a status array.
fn inserts_json(plan: &VideoPlan) -> Value {
    let entries: Vec<Value> = plan
        .inserts
        .iter()
        .map(|insert| {
            let controls: Map<String, Value> = insert
                .controls
                .iter()
                .map(|(name, value)| (name.clone(), json!(*value)))
                .collect();
            json!({
                "name": &insert.name,
                "bypass": insert.bypass,
                "controls": controls,
            })
        })
        .collect();
    Value::Array(entries)
}

/// The plan's sinks as they were asked for, before a worker binds them.
fn sink_specs_json(specs: &[SinkSpec]) -> Value {
    let entries: Vec<Value> = specs
        .iter()
        .map(|spec| match spec {
            SinkSpec::Preview { port } => json!({ "kind": "preview", "port": port }),
            SinkSpec::Broadcast {
                port,
                format,
                profile,
            } => json!({
                "kind": "broadcast",
                "port": port,
                "format": format.as_str(),
                "profile": profile.name(),
                "quality": profile.q,
                "height": profile.height,
            }),
            SinkSpec::Stream { port, format, .. } => json!({
                "kind": "stream",
                "port": port,
                "format": format.as_str(),
            }),
            SinkSpec::Png { dir, prefix } => json!({
                "kind": "png",
                "dir": dir.to_string_lossy(),
                "prefix": prefix,
            }),
        })
        .collect();
    Value::Array(entries)
}

/// The status list a stopped engine reports from its plan.
fn sink_specs_to_status(specs: &[SinkSpec]) -> Vec<SinkStatus> {
    specs
        .iter()
        .map(|spec| match spec {
            SinkSpec::Preview { port } => SinkStatus {
                name: "preview".to_string(),
                port: if *port == 0 { None } else { Some(*port) },
                format: None,
                profile: None,
            },
            SinkSpec::Broadcast {
                port,
                format,
                profile,
            } => SinkStatus {
                name: "broadcast".to_string(),
                port: if *port == 0 { None } else { Some(*port) },
                format: Some(format.as_str().to_string()),
                profile: Some(*profile),
            },
            SinkSpec::Stream { port, format, .. } => SinkStatus {
                name: "stream".to_string(),
                port: if *port == 0 { None } else { Some(*port) },
                format: Some(format.as_str().to_string()),
                profile: None,
            },
            SinkSpec::Png { .. } => SinkStatus {
                name: "png-file".to_string(),
                port: None,
                format: None,
                profile: None,
            },
        })
        .collect()
}

/// The dropped inserts, as JSON.
fn dropped_json(repair: &PlanRepair) -> Value {
    let entries: Vec<Value> = repair
        .dropped
        .iter()
        .map(|drop| json!({ "index": drop.index, "name": drop.name }))
        .collect();
    Value::Array(entries)
}

/// The clamped controls, as JSON, tagged with the stage they came from.
fn clamped_json(repair: &PlanRepair) -> Value {
    let mut entries = Vec::new();
    for (stage, changes) in [
        ("insert", &repair.clamped),
        ("geometry", &repair.geometry_clamped),
        ("timeline", &repair.timeline_clamped),
    ] {
        for change in changes {
            entries.push(json!({
                "stage": stage,
                "index": change.index,
                "effect": change.effect,
                "control": change.control,
                "from": change.from,
                "to": change.to,
            }));
        }
    }
    Value::Array(entries)
}

/// The problems `validate` still reports after repair.
fn problems_json(problems: &[PlanProblem]) -> Value {
    let entries: Vec<Value> = problems
        .iter()
        .map(|problem| json!({ "problem": problem.to_string() }))
        .collect();
    Value::Array(entries)
}

// --- the worker -------------------------------------------------------------

/// Build the source a worker will pull from.
///
/// A silent source may carry the plan's playback-speed stage. A source with an
/// audio path never does: its sound would stay at real time while its picture
/// moved, which is the one thing the sync rule forbids.
/// True when a source may carry the playback-speed stage.
///
/// Only a silent source may: moving a picture against its own audio is the
/// A/V-sync failure the effect contract exists to prevent. A time of 100 is the
/// identity and never wraps anything.
fn should_retime(spec: &SourceSpec, time: &TimePlan) -> bool {
    !time.is_identity() && spec.audio_path().is_none()
}

fn build_source(
    spec: &SourceSpec,
    time: &TimePlan,
    publish: &PublishHub,
    cameras: &CameraHub,
) -> Result<Box<dyn Source>, String> {
    let source = build_plain_source(spec, publish, cameras)?;
    if !should_retime(spec, time) {
        return Ok(source);
    }
    Ok(Box::new(RetimedSource::new(source, *time)))
}

/// Build the source itself, before any speed stage wraps it.
fn build_plain_source(
    spec: &SourceSpec,
    publish: &PublishHub,
    cameras: &CameraHub,
) -> Result<Box<dyn Source>, String> {
    match spec {
        SourceSpec::Test {
            width,
            height,
            fps,
            frames,
        } => Ok(Box::new(TestPatternSource::bars(
            *width, *height, *fps, *frames,
        ))),
        SourceSpec::Ffmpeg {
            path,
            width,
            height,
            fps,
            max_fps,
            scale,
            ..
        } => {
            let fps_cap = max_fps.map(|cap| fps.capped(FrameRate::hz(cap)));
            let built = match (fps_cap, *scale) {
                (Some(cap), true) => FfmpegSource::scaled_capped(path, *width, *height, *fps, cap),
                (Some(cap), false) => FfmpegSource::capped(path, *width, *height, *fps, cap),
                (None, true) => FfmpegSource::scaled(path, *width, *height, *fps),
                (None, false) => FfmpegSource::new(path, *width, *height, *fps),
            };
            built
                .map(|source| Box::new(source) as Box<dyn Source>)
                .map_err(|error| error.to_string())
        }
        #[cfg(feature = "gst")]
        SourceSpec::Gst {
            path,
            width,
            height,
            fps,
        } => build_gst_source(path, *width, *height, *fps),
        SourceSpec::Publish { id, .. } => publish.open(id).map_or_else(
            || Err(format!("publish source {id:?} is not bound in this plan")),
            |source| Ok(Box::new(source) as Box<dyn Source>),
        ),
        SourceSpec::Camera {
            device,
            width,
            height,
            fps,
        } => cameras
            .subscribe(device, *width, *height, *fps)
            .map(|source| Box::new(source) as Box<dyn Source>),
    }
}

/// Build a GStreamer source when the feature is on.
#[cfg(feature = "gst")]
fn build_gst_source(
    path: &PathBuf,
    width: u32,
    height: u32,
    fps: FrameRate,
) -> Result<Box<dyn Source>, String> {
    GstSource::new(path, width, height, fps)
        .map(|source| Box::new(source) as Box<dyn Source>)
        .map_err(|error| error.to_string())
}

/// The even, aspect-preserving size a `max_height` cap produces.
///
/// The height is the cap rounded down to an even number; the width follows the
/// source aspect, rounded to the nearest even number, so the encoder's yuv420p
/// never sees an odd dimension. A source already at or below the cap is left
/// alone: the cap never upscales a small file.
fn capped_dimensions(width: u32, height: u32, max_height: u32) -> (u32, u32) {
    let cap = (max_height & !1).max(2);
    if height <= cap {
        return (width, height);
    }
    let scaled = ((width as u64 * cap as u64 + height as u64 / 2) / height as u64) as u32;
    ((scaled & !1).max(2), cap)
}

/// The size the stream sink binds at: the geometry chain's output when a plan
/// changes the picture size, and the source's own shape otherwise.
///
/// The record sink already binds at the frame it is handed; the stream sink is
/// bound once, before the first frame, so it must be told the geometry the
/// worker will actually produce. A plan change that alters the output size
/// still rebinds by restarting the run (Music's Apply restarts the worker), so
/// the live shape-change drop path in `StreamSink::write` is not hit.
fn sink_dimensions(geometry: Option<&GeometryPlan>, info: &SourceInfo) -> (u32, u32) {
    geometry
        .and_then(|plan| plan.output_dimensions(info.width, info.height).ok())
        .unwrap_or((info.width, info.height))
}

/// The live stream's height ceiling: the plan's cap, or the historical 1080
/// when the plan names none.
///
/// A plan that asks for 2160 (4K) or 4320 (8K) is not scaled back to 1080: the
/// bound size is already capped to `min(source, max_height)`, so the ceiling is
/// the intended output. With no plan cap (Studio, Test, Gst) the sink keeps the
/// 1080 ceiling it has always had.
fn stream_ceiling(max_height: Option<u32>) -> u32 {
    max_height.unwrap_or(DEFAULT_STREAM_MAX_HEIGHT)
}

/// Bind every sink, reporting the actual preview port.
///
/// `audio` is the source file whose sound the stream sink should carry, when
/// the source has one; a synthetic or video-only source passes `None`.
///
/// `size` is the picture size the stream sink is bound at, from
/// [`sink_dimensions`], so a geometry plan that changes the picture size still
/// streams instead of freezing the client. `max_height` is the plan's cap and
/// becomes the stream ceiling; `None` falls back to 1080.
fn build_sinks(
    specs: &[SinkSpec],
    info: &SourceInfo,
    audio: Option<&Path>,
    size: (u32, u32),
    max_height: Option<u32>,
) -> Result<(Vec<Box<dyn Sink>>, Vec<SinkStatus>), String> {
    let ceiling = stream_ceiling(max_height);
    let mut sinks: Vec<Box<dyn Sink>> = Vec::with_capacity(specs.len());
    let mut status = Vec::with_capacity(specs.len());
    for spec in specs {
        match spec {
            SinkSpec::Png { dir, prefix } => {
                sinks.push(Box::new(PngFileSink::new(dir.clone(), prefix.clone())));
                status.push(SinkStatus {
                    name: "png-file".to_string(),
                    port: None,
                    format: None,
                    profile: None,
                });
            }
            SinkSpec::Preview { port } => {
                let sink = PreviewSink::bind(*port).map_err(|error| error.to_string())?;
                let bound = sink.local_addr().ok().map(|address| address.port());
                sinks.push(Box::new(sink));
                status.push(SinkStatus {
                    name: "preview".to_string(),
                    port: bound,
                    format: None,
                    profile: None,
                });
            }
            SinkSpec::Broadcast {
                port,
                format,
                profile,
            } => {
                let sink = BroadcastSink::bind_with_profile(*port, *format, *profile)
                    .map_err(|error| error.to_string())?;
                let bound = sink.local_addr().ok().map(|address| address.port());
                sinks.push(Box::new(sink));
                status.push(SinkStatus {
                    name: "broadcast".to_string(),
                    port: bound,
                    format: Some(format.as_str().to_string()),
                    profile: Some(*profile),
                });
            }
            SinkSpec::Stream {
                port,
                format,
                audio_filter,
            } => {
                let (width, height) = size;
                if width == 0 || height == 0 {
                    return Err(
                        "the stream sink needs a program with a non-zero width and height"
                            .to_string(),
                    );
                }
                let mut sink = StreamSink::bind(
                    *port,
                    *format,
                    width,
                    height,
                    info.fps,
                    audio.map(Path::to_path_buf),
                    ceiling,
                )
                .map_err(|error| error.to_string())?;
                sink.set_audio_filter(audio_filter.clone());
                let bound = sink.port().ok();
                sinks.push(Box::new(sink));
                status.push(SinkStatus {
                    name: "stream".to_string(),
                    port: bound,
                    format: Some(format.as_str().to_string()),
                    profile: None,
                });
            }
        }
    }
    Ok((sinks, status))
}

/// The wall time one frame occupies at `fps`.
/// The master's position now, from the last sample and the wall time since it
/// arrived. The video supervisor publishes the audio engine's sample about five
/// times a second; without this a frame would only be released on each update
/// and a 30 fps picture would run at the poll rate.
fn estimated_master(sample: u64, at: Instant, rate: u32, now: Instant) -> u64 {
    let elapsed = now.saturating_duration_since(at);
    sample.saturating_add((elapsed.as_secs_f64() * f64::from(rate)) as u64)
}

fn frame_duration(fps: &FrameRate) -> Duration {
    let numerator = u128::from(fps.numerator).max(1);
    let denominator = u128::from(fps.denominator);
    let nanos = 1_000_000_000u128 * denominator / numerator;
    Duration::from_nanos(u64::try_from(nanos).unwrap_or(u64::MAX))
}

/// Round a millisecond duration to output frames at `fps`.
fn frames_from_ms(ms: u32, fps: &FrameRate) -> u64 {
    let numerator = u128::from(ms) * u128::from(fps.numerator);
    let denominator = 1000u128 * u128::from(fps.denominator);
    let frames = (numerator + denominator / 2) / denominator;
    u64::try_from(frames).unwrap_or(u64::MAX)
}

/// Samples in one frame at `rate`, from the source's rational rate.
///
/// `rate / fps` where `fps` is `numerator/denominator`, i.e.
/// `rate * denominator / numerator`; a frame shorter than one sample still
/// occupies one so the drop window never collapses.
fn frame_samples(fps: &FrameRate, rate: u32) -> u64 {
    let numerator = u128::from(fps.numerator).max(1);
    let denominator = u128::from(fps.denominator);
    let samples = u128::from(rate) * denominator / numerator;
    u64::try_from(samples.max(1)).unwrap_or(u64::MAX)
}

/// What the master clock says to do with one frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ClockDecision {
    /// The master has reached the frame's target: apply and write it.
    Present,
    /// The master is still behind: keep the frame and poll again.
    Hold,
    /// The master has passed the frame by more than one frame: discard it.
    Drop,
}

/// Decide one frame against the audio engine's master sample.
///
/// Delegates to the P7 decode-to-clock seam
/// ([`crate::ffmpeg::frame_clock_sync`]): a frame within one frame length of
/// the master is presented, more than one frame early waits (Hold), and more
/// than one frame late is dropped so the preview catches up instead of showing
/// stale video. The seam is unit-agnostic, so this passes master samples
/// directly, keeping the one-frame boundary exact. `target` is the frame's
/// `pts` in master samples (a negative preroll clamps to zero), `master` is the
/// audio engine's current position and `frame_samples` is the frame's own
/// length.
fn clock_decision(target: i64, master: u64, frame_samples: u64) -> ClockDecision {
    let target = target.max(0) as i64;
    let frame = frame_samples.max(1) as i64;
    let master = master.min(i64::MAX as u64) as i64;
    let sync = crate::ffmpeg::frame_clock_sync(target, master, frame);
    match sync.action {
        crate::ffmpeg::FrameClockAction::Present => ClockDecision::Present,
        crate::ffmpeg::FrameClockAction::Wait => ClockDecision::Hold,
        crate::ffmpeg::FrameClockAction::Drop => ClockDecision::Drop,
    }
}

/// Present the first frame decoded after a seek even when the master clock
/// has already passed it, consuming `present_first_after_seek`.
///
/// A seek respawns the decoder: measured on a 720p file (release, loaded box)
/// that respawn plus the first decode took ~200-400 ms, and the master kept
/// advancing meanwhile, so the ordinary drop-resync decoded-and-discarded
/// frames for a further ~200 ms and first presented a frame stamped well past
/// the seek target. Showing the landing frame instead costs one frame stamped
/// at most that decode latency behind the master; the frames after it resync
/// by dropping as usual. A `Hold` keeps the flag (nothing was presented yet);
/// the first `Present` or converted `Drop` consumes it.
fn seek_aware_clock_decision(
    decision: ClockDecision,
    present_first_after_seek: &mut bool,
) -> ClockDecision {
    match decision {
        ClockDecision::Hold => ClockDecision::Hold,
        ClockDecision::Present => {
            *present_first_after_seek = false;
            ClockDecision::Present
        }
        ClockDecision::Drop if *present_first_after_seek => {
            *present_first_after_seek = false;
            ClockDecision::Present
        }
        ClockDecision::Drop => ClockDecision::Drop,
    }
}

/// Detect a backward jump in the master clock and return the program `pts` to
/// re-anchor at, or `None` for normal forward motion and small jitter.
///
/// A master sample behind the previous one by more than
/// `max(2 * frame_samples, rate / 4)` is a seek, not measurement noise: at
/// 48 kHz that floor is 250 ms. A smaller step backward holds as before. The
/// returned value is the new master position in nanoseconds, which is where the
/// source is moved so its own `pts` maps directly again.
fn backward_seek(prev: u64, master: u64, rate: u32, frame_samples: u64) -> Option<i64> {
    if master >= prev {
        return None;
    }
    let behind = prev - master;
    let threshold = frame_samples.saturating_mul(2).max(u64::from(rate) / 4);
    if behind > threshold {
        Some(samples_to_pts_ns(master, rate))
    } else {
        None
    }
}

/// Discard the per-run state that belongs to the old position after a seek.
///
/// The frame already decoded (or held) is from before the jump, so it is
/// dropped; the next `next_frame` produces the one due at the new position. The
/// timeline restarts from the plan, exactly as a new program does.
fn reset_after_seek(
    shared: &Shared,
    timeline: &mut TimelineStage,
    pending: &mut Option<MixerFrame>,
    last_output: &mut Option<Frame>,
    frame_index: &mut u64,
) {
    *pending = None;
    *last_output = None;
    *frame_index = 0;
    let plan_timeline = {
        let inner = lock(shared);
        inner.video_plan.timeline.clone().unwrap_or_default()
    };
    *timeline = TimelineStage::new(plan_timeline);
}

/// The wall-clock deadline with the plan's read-ahead removed.
///
/// Starting the deadline in the past makes the worker run that far ahead of
/// real time until the viewer has buffered it, then pace normally. A platform
/// `Instant` that cannot represent the subtraction simply starts at `now`.
fn readahead_deadline(now: Instant, readahead: Duration) -> Instant {
    now.checked_sub(readahead).unwrap_or(now)
}

/// Sleep until `deadline`, in short slices, so `stop` is noticed promptly.
///
/// Returns `false` when `stop` was set before the deadline arrived.
fn sleep_until(deadline: Instant, stop: &AtomicBool) -> bool {
    loop {
        if stop.load(Ordering::SeqCst) {
            return false;
        }
        let now = Instant::now();
        if now >= deadline {
            return true;
        }
        thread::sleep((deadline - now).min(Duration::from_millis(5)));
    }
}

/// How a bounded decoder restart ended.
enum RestartResult {
    /// A fresh mixer, already seeked to the last program position.
    Ready(ProgramMixer),
    /// The stop flag was set while waiting to retry.
    Stopped,
    /// The restart budget is spent; the text is the last failure.
    Failed(String),
}

/// Rebuild the program source after a decoder failure, up to
/// [`MAX_DECODER_RESTARTS`] times.
///
/// The rebuilt source is seeked to the last program position (`last_output`, or
/// the mixer's cursor before the first output frame), so the picture resumes
/// where it was rather than at the file's start. The sinks and the recorder are
/// untouched: a recoverable fault must not stop the preview. A build that keeps
/// failing spends the budget, and the last failure is returned to the caller's
/// existing error path.
fn restart_source(
    spec: &Option<SourceSpec>,
    mixer: &ProgramMixer,
    last_output: &Option<Frame>,
    attempts: &mut u32,
    shared: &Shared,
    stop: &AtomicBool,
    time: &TimePlan,
    publish: &PublishHub,
    cameras: &CameraHub,
    error: &SourceError,
) -> RestartResult {
    let resume_pts = last_output
        .as_ref()
        .map(Frame::pts)
        .or_else(|| mixer.last_program_pts())
        .unwrap_or(0)
        .max(0);
    let Some(spec) = spec else {
        return RestartResult::Failed(error.to_string());
    };
    let mut last_failure = error.to_string();
    while *attempts < MAX_DECODER_RESTARTS {
        *attempts += 1;
        match build_source(spec, time, publish, cameras) {
            Ok(source) => {
                let mut fresh = ProgramMixer::new(source);
                let seek_error = fresh.seek_to(resume_pts).err();
                let mut inner = lock(shared);
                inner.last_error = Some(match seek_error {
                    None => format!(
                        "source error: {error}; restarted the decoder at {} ms",
                        resume_pts / 1_000_000
                    ),
                    Some(seek_error) => format!(
                        "source error: {error}; restarted the decoder but could not seek: {seek_error}"
                    ),
                });
                return RestartResult::Ready(fresh);
            }
            Err(build_error) => {
                last_failure =
                    format!("source error: {error}; rebuilding the decoder failed: {build_error}");
                let mut inner = lock(shared);
                inner.last_error = Some(last_failure.clone());
                drop(inner);
                // Do not spin on a decoder that fails instantly.
                if !sleep_until(
                    Instant::now() + Duration::from_millis(DECODER_RESTART_PAUSE_MS),
                    stop,
                ) {
                    return RestartResult::Stopped;
                }
            }
        }
    }
    RestartResult::Failed(last_failure)
}

/// Publish the end of a run.
///
/// `end_reason` is the distinct clean-end signal: `"eof"` for a natural source
/// end, `"error"` for a fault. A clean finish also clears `last_error`, because
/// a recovered decoder restart leaves it set and a finished episode would
/// otherwise look like a fault to a client watching for the end.
fn finish_worker(shared: &Shared, frames: u64, error: Option<String>) {
    let mut inner = lock(shared);
    inner.frames = frames;
    inner.running = false;
    match error {
        Some(error) => {
            inner.end_reason = Some("error".to_string());
            inner.last_error = Some(error);
        }
        None => {
            inner.end_reason = Some("eof".to_string());
            inner.last_error = None;
        }
    }
}

// --- the single-process hardware transcode ---------------------------------
//
// The ordinary worker decodes every frame to RGBA in system memory, runs the
// Rust graph and re-encodes. That download/convert/re-upload is the dominant
// cost: measured on the laptop iGPU, `-hwaccel auto -pix_fmt rgba` at 1080p60
// was 482% of one core, while the same file decoded, scaled and encoded on the
// GPU in one process was 92%. This path is chosen when the plan asks for no
// CPU pixel stage: no effects, geometry, timeline, overlay, record or playback
// speed, and the sound is muxed (an audio-engine master needs the worker's
// clock pacing). An empty effect plan is the common case, so a plain file play
// gets the GPU transcode; anything with a pixel stage keeps the frame graph -
// effects alone must never push the CPU cost back to the frame graph's level.

/// A run the engine can hand to one VA-API ffmpeg process.
struct DirectRun {
    /// The file to transcode.
    path: PathBuf,
    /// The program's output width (already capped by the plan).
    width: u32,
    /// The program's output height (already capped by the plan).
    height: u32,
    /// The effective program rate, already capped by the plan.
    fps: FrameRate,
    /// True when the file's own shape is taller than `width`/`height`.
    scale: bool,
    /// True when the plan capped the source's frame rate.
    drop_fps: bool,
    /// True when the source's sound is muxed into the stream.
    audio: bool,
    /// The plan's audio filter chain (the Music EQ/normalization), if any.
    audio_filter: Option<String>,
    /// The requested loopback port, or zero.
    port: u16,
    /// The encoder this run uses: `h264_vaapi` on a machine with a render
    /// node, or `libx264` on one without. Either way it is one ffmpeg process
    /// and no frame crosses a pipe as RGBA.
    encoder: HwEncoder,
}

/// The reason a direct run was or was not chosen, for the status line.
fn direct_candidate(
    encoder: HwEncoder,
    source: &SourceSpec,
    sinks: &[SinkSpec],
    plan: &VideoPlan,
    overlay: bool,
    mux_audio: bool,
    record: bool,
    time_identity: bool,
) -> Option<DirectRun> {
    // A hardware transcode is the cheap path when the machine has a render
    // node. A machine without one is not stuck with the frame graph: one
    // libx264 process still decodes, scales and encodes inside ffmpeg, so no
    // frame is downloaded to RGBA, touched in Rust and uploaded again (the
    // measured 482% of a core against a fraction of that for one transcode).
    // QSV and NVENC keep the frame graph until their upload path is proven.
    // An audio-engine master is no longer a reason to refuse the direct run.
    // When jawnos-audio owns the sound the plan sets `mux_audio: false`, and
    // this path then writes pictures only (`-an`) while `-re` paces the file at
    // its native rate: the same wall clock the audio transport starts from, so
    // the picture is not chasing anything. What it does not do is drop frames
    // to follow a master that is told to go faster or slower, so a playback
    // rate change or a scrub still drops to the frame graph `time_identity`.
    if !matches!(encoder, HwEncoder::Vaapi | HwEncoder::Software)
        || record
        || !time_identity
    {
        return None;
    }
    let SourceSpec::Ffmpeg {
        path,
        width,
        height,
        fps,
        scale,
        max_fps,
        ..
    } = source
    else {
        return None;
    };
    if *width == 0 || *height == 0 {
        return None;
    }
    let [SinkSpec::Stream {
        port,
        format: StreamFormat::Fmp4,
        audio_filter,
    }] = sinks
    else {
        return None;
    };
    // A bypassed insert is out of the signal path: `plan.pipeline()` skips it,
    // so the frame graph would touch exactly the same pixels as the GPU
    // transcode. Music sends its effects rack as inserts whether the rack is
    // switched on or not, and `plan.names()` keeps bypassed inserts, so
    // testing the name list would drag a plain file play back onto the ~400%
    // CPU path for an effect nobody can hear or see. Only a live insert is a
    // pixel stage.
    let any_effect = plan.inserts.iter().any(|insert| !insert.bypass);
    if any_effect
        || !plan.geometry_names().is_empty()
        || !plan.timeline_names().is_empty()
        || overlay
    {
        return None;
    }
    Some(DirectRun {
        path: path.clone(),
        width: *width,
        height: *height,
        fps: *fps,
        scale: *scale,
        drop_fps: max_fps.is_some(),
        // The plan decides who owns the sound: muxed into the stream, or left
        // to jawnos-audio with the transcode writing pictures only.
        audio: mux_audio,
        audio_filter: audio_filter.clone(),
        port: *port,
        encoder,
    })
}

/// True when ffprobe names the file's first video stream `h264`.
///
/// The direct transcode is wired for H.264: `-hwaccel vaapi` can decode it and
/// `h264_vaapi` re-encodes it. A file VA-API cannot decode (an MPEG-4 Part 2
/// AVI, for example) must stay on the frame graph, which decodes in software
/// and feeds the existing encoder. A missing ffprobe or a probe failure keeps
/// the frame graph too.
fn source_is_h264(path: &Path) -> bool {
    let output = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=codec_name",
            "-of",
            "default=nw=1:nk=1",
        ])
        .arg(path)
        .output();
    match output {
        Ok(output) if output.status.success() => {
            codec_name_is_h264(&String::from_utf8_lossy(&output.stdout))
        }
        _ => false,
    }
}

/// Whether one ffprobe codec name is H.264 (kept pure for the unit test).
fn codec_name_is_h264(name: &str) -> bool {
    name.trim().eq_ignore_ascii_case("h264")
}

/// The ffmpeg argument list for one direct VA-API transcode.
///
/// `-ss` and `-re` are input options, so they sit before `-i`; the scale, rate
/// and codec options follow it. The output is the same fragmented MP4 the
/// ordinary stream sink publishes, so the Manager, the browser and the native
/// shell need no new contract.
fn direct_transcode_arguments(run: &DirectRun, start_seconds: f64) -> Vec<String> {
    let strings = |parts: &[&str]| -> Vec<String> { parts.iter().map(|part| part.to_string()).collect() };
    let (rate, gop) = crate::sink::stream_rate(run.fps);
    let (_level, maxrate, bufsize) = crate::sink::h264_level_and_bitrate(run.width, run.height, run.fps);
    let gop = gop.to_string();
    let mut args = strings(&["-nostdin", "-hide_banner", "-loglevel", "error"]);
    if start_seconds > 0.0 {
        args.push("-ss".to_string());
        args.push(format!("{start_seconds:.3}"));
    }
    // A local file has no transport of its own, so pace it at its native rate.
    // The browser or the native shell then sees the same wall clock the old
    // worker produced, without the decoder racing the whole file into memory.
    args.push("-re".to_string());
    if run.encoder == HwEncoder::Vaapi {
        args.extend(strings(&[
            "-hwaccel",
            "vaapi",
            "-hwaccel_output_format",
            "vaapi",
            "-i",
        ]));
    } else {
        // The software run decodes in ffmpeg itself: no hardware decoder, and
        // still no RGBA frame through a pipe.
        args.push("-i".to_string());
    }
    args.push(run.path.to_string_lossy().into_owned());
    // The encoder only writes an nv12 surface, so the filter chain must always
    // name one: a source that is not already 8-bit 4:2:0 (a DV or DivX AVI, a
    // 4:2:2 camera file) or a run that needs no scale would otherwise hand
    // ffmpeg a surface h264_vaapi refuses, and the transcode would exit at
    // once. `scale_vaapi` with no width or height is the identity scale, so one
    // filter covers both cases.
    if run.encoder == HwEncoder::Vaapi {
        let filter = if run.scale {
            format!(
                "scale_vaapi=w={}:h={}:format=nv12",
                run.width, run.height
            )
        } else {
            "scale_vaapi=format=nv12".to_string()
        };
        args.extend(strings(&["-vf", filter.as_str()]));
    } else if run.scale {
        // The software encoder reads system-memory frames, so the scale runs
        // here instead of on a VA-API surface. `-pix_fmt yuv420p` below is
        // what makes a 4:2:2 or 4:4:4 source encodable at all.
        let filter = format!("scale=w={}:h={}", run.width, run.height);
        args.extend(strings(&["-vf", filter.as_str()]));
    }
    if run.drop_fps {
        args.extend(strings(&["-r", rate.as_str()]));
    }
    args.extend(strings(&["-map", "0:v:0"]));
    if run.audio {
        args.extend(strings(&["-map", "0:a:0?"]));
        // Music's equalizer and normalization ride the muxed sound, exactly as
        // they do on the frame-graph path; `-af` belongs to the output.
        if let Some(filter) = run.audio_filter.as_deref() {
            if !filter.is_empty() {
                args.extend(strings(&["-af", filter]));
            }
        }
        args.extend(strings(&["-c:a", "aac", "-b:a", "128k"]));
    } else {
        args.push("-an".to_string());
    }
    match run.encoder {
        HwEncoder::Vaapi => args.extend(strings(&[
            "-vaapi_device",
            hwaccel::vaapi_device(),
            "-c:v",
            "h264_vaapi",
            "-qp",
            "23",
            // Hardware reordering would put the picture one frame behind the
            // muxed sound, exactly as the RGBA encoder path already avoids.
            "-bf",
            "0",
            "-g",
            gop.as_str(),
            "-maxrate",
            maxrate,
            "-bufsize",
            bufsize,
        ])),
        // Only Vaapi and Software reach this function (see direct_candidate):
        // the rest encode with libx264, whose options mirror the frame graph's
        // software encoder so the stream a viewer sees is the same shape.
        _ => args.extend(strings(&[
            "-c:v",
            "libx264",
            "-preset",
            "veryfast",
            "-tune",
            "zerolatency",
            "-profile:v",
            "baseline",
            "-pix_fmt",
            "yuv420p",
            "-crf",
            "23",
            "-bf",
            "0",
            "-g",
            gop.as_str(),
            "-maxrate",
            maxrate,
            "-bufsize",
            bufsize,
        ])),
    }
    args.extend(strings(&[
        "-frag_duration",
        "50000",
        "-movflags",
        "frag_keyframe+empty_moov+default_base_moof",
        "-f",
        "mp4",
        "pipe:1",
    ]));
    args
}

/// One direct ffmpeg process and its bounded chunk channel.
struct DirectFfmpeg {
    child: Child,
    chunks: Option<Receiver<Vec<u8>>>,
    reader: Option<JoinHandle<()>>,
    /// The last few KiB of ffmpeg's stderr, for a failure that names a reason.
    stderr_tail: Arc<Mutex<String>>,
    stderr_reader: Option<JoinHandle<()>>,
}

impl DirectFfmpeg {
    fn spawn(run: &DirectRun, start_seconds: f64) -> Result<Self, String> {
        let arguments = direct_transcode_arguments(run, start_seconds);
        let mut child = Command::new("ffmpeg")
            .args(&arguments)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| format!("could not start the direct transcode: {error}"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| "the direct transcode exposed no stdout".to_string())?;
        let stderr = child
            .stderr
            .take()
            .ok_or_else(|| "the direct transcode exposed no stderr".to_string())?;
        let stderr_tail = Arc::new(Mutex::new(String::new()));
        let tail = Arc::clone(&stderr_tail);
        let stderr_reader = thread::spawn(move || read_direct_stderr(stderr, tail));
        let (sender, chunks) = sync_channel(16);
        let reader = thread::spawn(move || read_direct_chunks(stdout, sender));
        Ok(Self {
            child,
            chunks: Some(chunks),
            reader: Some(reader),
            stderr_tail,
            stderr_reader: Some(stderr_reader),
        })
    }

    /// Drain encoded chunks, write what the client will take, and report an end.
    fn pump(
        &mut self,
        client: &mut Option<TcpStream>,
        pending: &mut Vec<u8>,
    ) -> Result<DirectPump, String> {
        if let Some(chunks) = self.chunks.as_ref() {
            for chunk in chunks.try_iter() {
                pending.extend_from_slice(&chunk);
            }
        }
        // The manager drops a relay past 8 MB; a direct sink must not grow
        // without bound either.
        if pending.len() > 8 * 1024 * 1024 {
            return Err("the direct stream fell more than 8 MB behind".to_string());
        }
        if let Some(stream) = client.as_mut() {
            let mut written = 0usize;
            while written < pending.len() {
                match stream.write(&pending[written..]) {
                    Ok(0) => {
                        *client = None;
                        pending.clear();
                        return Ok(DirectPump::Disconnected);
                    }
                    Ok(count) => written += count,
                    Err(error) if error.kind() == std::io::ErrorKind::WouldBlock => break,
                    Err(_) => {
                        *client = None;
                        pending.clear();
                        return Ok(DirectPump::Disconnected);
                    }
                }
            }
            pending.drain(..written);
        }
        if let Some(status) = self
            .child
            .try_wait()
            .map_err(|error| format!("could not read the direct transcode: {error}"))?
        {
            if pending.is_empty() {
                return Ok(DirectPump::Ended(status, self.stderr_text()));
            }
        }
        Ok(DirectPump::Running)
    }

    /// The last stderr tail, trimmed, or an empty string.
    fn stderr_text(&self) -> String {
        self.stderr_tail
            .lock()
            .map(|tail| tail.trim().to_string())
            .unwrap_or_default()
    }

    fn kill(&mut self) {
        // Dropping the receiver unblocks a reader waiting on a full channel.
        self.chunks.take();
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
        if let Some(reader) = self.stderr_reader.take() {
            let _ = reader.join();
        }
    }
}

impl Drop for DirectFfmpeg {
    fn drop(&mut self) {
        self.kill();
    }
}

/// What one pump pass found.
enum DirectPump {
    Running,
    Disconnected,
    Ended(std::process::ExitStatus, String),
}

/// Read the transcode's stdout in bounded chunks, like the stream encoder.
fn read_direct_chunks(mut stdout: impl Read, sender: SyncSender<Vec<u8>>) {
    let mut buffer = [0u8; 64 * 1024];
    loop {
        match stdout.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => {
                if sender.send(buffer[..read].to_vec()).is_err() {
                    break;
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
}

/// Drain the transcode's stderr so a failure names ffmpeg's own reason.
fn read_direct_stderr(mut stderr: impl Read, tail: Arc<Mutex<String>>) {
    let mut buffer = [0u8; 4096];
    let mut collected: Vec<u8> = Vec::new();
    loop {
        match stderr.read(&mut buffer) {
            Ok(0) => break,
            Ok(read) => {
                collected.extend_from_slice(&buffer[..read]);
                if collected.len() > 4096 {
                    let excess = collected.len() - 4096;
                    collected.drain(..excess);
                }
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    let text = String::from_utf8_lossy(&collected).into_owned();
    if let Ok(mut guard) = tail.lock() {
        *guard = text;
    }
}

/// Run one direct transcode, publishing the same loopback sink the normal
/// stream sink would.
///
/// Returns `Err` only before the run is announced, so `run_worker` can fall
/// back to the frame graph when the process or the listener cannot start. A
/// later failure is published through the run's own status.
fn run_direct_worker(
    run: DirectRun,
    shared: Arc<Shared>,
    stop: Arc<AtomicBool>,
) -> Result<(), String> {
    // Spawn before binding: a probe that passed but a process that cannot
    // start is still a clean reason to take the ordinary path.
    let mut active = Some(DirectFfmpeg::spawn(&run, 0.0)?);
    let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, run.port))
        .map_err(|error| format!("bind the direct stream: {error}"))?;
    listener
        .set_nonblocking(true)
        .map_err(|error| format!("the direct stream listener: {error}"))?;
    let port = listener
        .local_addr()
        .map_err(|error| format!("the direct stream address: {error}"))?
        .port();
    {
        let mut inner = lock(&shared);
        inner.frames = 0;
        inner.source_name = "ffmpeg-direct".to_string();
        inner.sink_status = vec![SinkStatus {
            name: "stream".to_string(),
            port: Some(port),
            format: Some(StreamFormat::Fmp4.as_str().to_string()),
            profile: None,
        }];
    }

    let mut client: Option<TcpStream> = None;
    let mut pending: Vec<u8> = Vec::new();
    let mut position = 0.0f64;
    let mut frames = 0u64;
    let mut last_tick = Instant::now();
    let mut ended = false;
    let overlay_generation = {
        let inner = lock(&shared);
        inner.overlay_generation
    };

    while !stop.load(Ordering::SeqCst) {
        // A stage this path cannot render arriving mid-run is a visible error,
        // never a silent no-op: the caller asked for pixels the GPU transcode
        // does not touch.
        let unsupported = {
            let mut inner = lock(&shared);
            let unsupported = if inner.overlay_generation != overlay_generation {
                Some("the direct transcode cannot add an overlay mid-run")
            } else if inner.record_command.is_some() {
                Some("the direct transcode cannot record mid-run")
            } else if inner.switch_request.is_some() {
                Some("the direct transcode cannot switch programs mid-run")
            } else {
                None
            };
            if unsupported.is_some() {
                inner.record_command = None;
                inner.switch_request = None;
            }
            unsupported
        };
        if let Some(message) = unsupported {
            finish_worker(&shared, frames, Some(message.to_string()));
            if let Some(stream) = client.take() {
                let _ = stream.shutdown(std::net::Shutdown::Both);
            }
            return Ok(());
        }
        let (seek, paused) = {
            let mut inner = lock(&shared);
            (inner.seek_request.take(), inner.paused)
        };
        if let Some(request) = seek {
            position = request.master_sample as f64 / f64::from(request.rate.max(1));
            pending.clear();
            if let Some(mut previous) = active.take() {
                previous.kill();
            }
            match DirectFfmpeg::spawn(&run, position) {
                Ok(fresh) => active = Some(fresh),
                Err(error) => {
                    finish_worker(&shared, frames, Some(error));
                    return Ok(());
                }
            }
            last_tick = Instant::now();
            ended = false;
        }

        if client.is_none() {
            if let Ok((stream, _)) = listener.accept() {
                let _ = stream.set_nodelay(true);
                let _ = stream.set_nonblocking(true);
                client = Some(stream);
                if active.is_none() {
                    match DirectFfmpeg::spawn(&run, position) {
                        Ok(fresh) => active = Some(fresh),
                        Err(error) => {
                            finish_worker(&shared, frames, Some(error));
                            return Ok(());
                        }
                    }
                }
            }
        }

        // A viewer that goes away takes its process with it: a new viewer
        // starts at the last second this run presented, not mid-fragment.
        if client.is_none() {
            if let Some(mut previous) = active.take() {
                previous.kill();
            }
            pending.clear();
        }

        if !paused && !ended {
            if let (Some(process), Some(_)) = (active.as_mut(), client.as_ref()) {
                match process.pump(&mut client, &mut pending) {
                    Ok(DirectPump::Running) => {}
                    Ok(DirectPump::Disconnected) => {
                        if let Some(mut previous) = active.take() {
                            previous.kill();
                        }
                        pending.clear();
                    }
                    Ok(DirectPump::Ended(status, tail)) => {
                        ended = true;
                        if !status.success() {
                            let code = status.code().unwrap_or(-1);
                            let reason = if tail.is_empty() {
                                format!("the direct transcode exited ({code})")
                            } else {
                                format!("the direct transcode exited ({code}): {tail}")
                            };
                            // A transcode that dies is not the end of the run.
                            // The frame graph can still play the file, and on a
                            // machine whose VA-API refuses this source it is the
                            // only path that works. Hand the run back so
                            // `run_worker` falls through to it instead of
                            // publishing a sink no viewer can read.
                            eprintln!("jawn-video: {reason}; using the frame graph");
                            if let Some(stream) = client.take() {
                                let _ = stream.shutdown(std::net::Shutdown::Both);
                            }
                            return Err(reason);
                        }
                    }
                    Err(error) => {
                        finish_worker(&shared, frames, Some(error));
                        if let Some(stream) = client.take() {
                            let _ = stream.shutdown(std::net::Shutdown::Both);
                        }
                        return Ok(());
                    }
                }
            }
        }

        let now = Instant::now();
        if !paused && !ended && client.is_some() {
            let elapsed = now.saturating_duration_since(last_tick).as_secs_f64();
            position += elapsed;
            frames = (position.max(0.0) * run.fps.as_f64()) as u64;
            let mut inner = lock(&shared);
            inner.frames = frames;
        }
        last_tick = now;

        if ended && pending.is_empty() {
            break;
        }
        if !sleep_until(now + Duration::from_millis(5), &stop) {
            break;
        }
    }

    if let Some(mut process) = active.take() {
        process.kill();
    }
    if let Some(mut stream) = client.take() {
        let _ = stream.flush();
        let _ = stream.shutdown(std::net::Shutdown::Both);
    }
    finish_worker(&shared, frames, None);
    Ok(())
}

/// Publish the program name and running transition when they change.
fn publish_program(
    shared: &Shared,
    mixer: &ProgramMixer,
    published_name: &mut String,
    published_transition: &mut Option<(TransitionKind, BlendMode, u64)>,
) {
    let name = mixer.program_name().to_string();
    let status = mixer.transition_status();
    if name == *published_name && status == *published_transition {
        return;
    }
    *published_name = name.clone();
    *published_transition = status;
    let mut inner = lock(shared);
    inner.source_name = name;
    inner.transition = status.map(|(kind, mode, remaining)| TransitionStatus {
        kind: kind.as_str().to_string(),
        mode: mode.as_str().to_string(),
        remaining,
    });
}

/// Close and reap a live recording, publishing its last known numbers.
///
/// Called on an explicit stop, the end of the stream, a worker error and a new
/// record request. It never fails the caller: ffmpeg's verdict lands in
/// `status.recording.error`, because a recording fault must not stop the
/// preview.
fn finalize_recording(
    shared: &Shared,
    recorder: &mut Option<RecordSink>,
    pending: &mut Option<RecordRequest>,
) -> Option<String> {
    *pending = None;
    let Some(mut sink) = recorder.take() else {
        let mut inner = lock(shared);
        inner.record.on = false;
        return None;
    };
    let path = sink.path().to_path_buf();
    let frames = sink.frames();
    let width = sink.width();
    let height = sink.height();
    let error = sink.finish().err().map(|failure| failure.to_string());
    let mut inner = lock(shared);
    inner.record.on = false;
    inner.record.path = Some(path);
    inner.record.frames = frames;
    inner.record.width = width;
    inner.record.height = height;
    inner.record.error = error.clone();
    error
}

/// Publish a recording that is waiting for its first frame.
fn publish_record_request(shared: &Shared, request: &RecordRequest) {
    let mut inner = lock(shared);
    inner.record = RecordStatus {
        on: true,
        path: Some(request.path.clone()),
        ..RecordStatus::default()
    };
}

/// The frame loop: pull, apply, write every sink, pace, repeat.
///
/// The source, the pipeline and the sinks all belong to this thread. A change
/// from the control thread is picked up between frames: a `param` rebuilds the
/// pipeline only, while a new `plan` also finishes the old sinks and binds the
/// new ones (a PNG sink therefore restarts at frame zero — the simple rule the
/// design asks for).
///
/// A `switch` is picked up the same way. The worker builds the target source
/// here (a [`Source`] is not `Send`), so a failed build only records
/// `last_error`; the current program keeps running. A cut swaps the program at
/// the next frame; a fade or wipe blends two frames per iteration and makes the
/// target the program when the duration is spent. Either way the output `pts`
/// continues the program timeline, and the one-shot timeline stage is rebuilt
/// for the new program.
///
/// An overlay is the final stage: after geometry, the effects and the timeline
/// and before the sinks, so every sink (and any future recorder or broadcast)
/// carries it. A new `overlay` command swaps the image; a stop or start does
/// not clear it.
fn run_worker(
    source_spec: SourceSpec,
    initial_sinks: Vec<SinkSpec>,
    shared: Arc<Shared>,
    stop: Arc<AtomicBool>,
    initial_record: Option<RecordRequest>,
    publish: Arc<PublishHub>,
    cameras: CameraHub,
) {
    let mut recorder: Option<RecordSink> = None;
    let mut pending_record = initial_record;
    let time: TimePlan = {
        let inner = lock(&shared);
        inner.video_plan.time.unwrap_or_default()
    };

    // A plan with no CPU pixel stage is one transcode process, not a frame
    // graph. A hardware run can only take H.264: VA-API decodes and re-encodes
    // that, and a codec it cannot (an MPEG-4 AVI) keeps the frame graph. A
    // software run decodes the file inside ffmpeg, so any codec ffmpeg can read
    // takes the direct path - the laptop's AVI included. The worker also falls
    // through to the ordinary source when the process or listener cannot start.
    let direct = {
        let encoder = hwaccel::selected_encoder();
        let decodable = match &source_spec {
            SourceSpec::Ffmpeg { path, .. } => match encoder {
                HwEncoder::Vaapi => source_is_h264(path),
                HwEncoder::Software => true,
                _ => false,
            },
            _ => false,
        };
        if !decodable {
            None
        } else {
            let inner = lock(&shared);
            direct_candidate(
                encoder,
                &source_spec,
                &initial_sinks,
                &inner.video_plan,
                inner.overlay.is_some(),
                inner.mux_audio,
                pending_record.is_some(),
                time.is_identity(),
            )
        }
    };
    if let Some(direct) = direct {
        match run_direct_worker(direct, Arc::clone(&shared), Arc::clone(&stop)) {
            Ok(()) => return,
            Err(error) => {
                eprintln!(
                    "jawn-video: the direct transcode could not start ({error}); using the frame graph"
                );
            }
        }
    }

    let source = match build_source(&source_spec, &time, &publish, &cameras) {
        Ok(source) => source,
        Err(message) => {
            finalize_recording(&shared, &mut recorder, &mut pending_record);
            finish_worker(&shared, 0, Some(message));
            return;
        }
    };
    let mut mixer = ProgramMixer::new(source);
    let (mut geometry, mut timeline) = {
        let inner = lock(&shared);
        (
            inner.video_plan.geometry.clone(),
            TimelineStage::new(inner.video_plan.timeline.clone().unwrap_or_default()),
        )
    };
    let (sink_width, sink_height) = sink_dimensions(geometry.as_ref(), &mixer.program_info());
    let mux_audio = {
        let inner = lock(&shared);
        inner.mux_audio
    };
    let (mut sinks, mut sink_status) = match build_sinks(
        &initial_sinks,
        &mixer.program_info(),
        if mux_audio {
            source_spec.audio_path()
        } else {
            None
        },
        (sink_width, sink_height),
        source_spec.max_height(),
    ) {
        Ok(built) => built,
        Err(message) => {
            finalize_recording(&shared, &mut recorder, &mut pending_record);
            finish_worker(&shared, 0, Some(message));
            return;
        }
    };

    let (mut seen_pipeline, mut seen_sinks) = {
        let mut inner = lock(&shared);
        inner.source_name = mixer.program_name().to_string();
        inner.transition = None;
        inner.sink_status = std::mem::take(&mut sink_status);
        (inner.pipeline_generation, inner.sink_generation)
    };
    let mut pipeline = {
        let inner = lock(&shared);
        inner.video_plan.pipeline()
    };
    let (mut seen_overlay, mut overlay) = {
        let inner = lock(&shared);
        (inner.overlay_generation, inner.overlay.clone())
    };
    if let Some(request) = &pending_record {
        publish_record_request(&shared, request);
    }

    let mut frames: u64 = 0;
    let mut frame_index: u64 = 0;
    let mut last_output: Option<Frame> = None;
    // A Music plan asks for read-ahead, so the first deadline sits that far in
    // the past: the worker bursts until the viewer holds the lead, then paces.
    let readahead = {
        let inner = lock(&shared);
        Duration::from_millis(inner.readahead_ms)
    };
    let mut deadline = readahead_deadline(Instant::now(), readahead);
    // A frame held back by the master clock waits here across loop iterations,
    // so a hold re-evaluates the same frame instead of decoding the next one.
    let mut pending: Option<MixerFrame> = None;
    let mut master_mode = false;
    let mut published_name = mixer.program_name().to_string();
    let mut published_transition: Option<(TransitionKind, BlendMode, u64)> = None;
    // The source the program is meant to show: the initial plan's source, then
    // the last switch target that built. A decoder failure rebuilds this one.
    let mut current_spec = Some(source_spec);
    // The next program queued for the current one's end, adopted on the cut.
    let mut queued_spec: Option<SourceSpec> = None;
    // Consecutive decoder failures; any frame that decodes resets it.
    let mut decoder_attempts: u32 = 0;
    // The previous master sample, so a backward seek can be told from jitter.
    let mut last_master: Option<u64> = None;
    // True while the run was paused on the previous iteration, so the resume
    // edge can restart pacing rather than burst the frames held behind it.
    let mut was_paused = false;
    // Set by a seek that lands while paused: present the new position once,
    // then go quiet again.
    let mut present_once = false;
    // Set by an applied seek: present the first decoded frame at the new
    // position even if the master has passed it while the decoder respawned
    // (see `seek_aware_clock_decision`).
    let mut present_first_after_seek = false;

    while !stop.load(Ordering::SeqCst) {
        // A seek is applied before anything else in the loop, including before
        // the first `next_frame`, so a request sent before `start` lands before
        // the first frame. On success the old pending frame is discarded; on
        // failure the request is still cleared so the loop cannot spin on it.
        let (seek, paused_at_seek) = {
            let mut inner = lock(&shared);
            (inner.seek_request.take(), inner.paused)
        };
        if let Some(request) = seek {
            let target_pts = samples_to_pts_ns(request.master_sample, request.rate);
            match mixer.seek_to(target_pts) {
                Ok(()) => {
                    queued_spec = None;
                    reset_after_seek(
                        &shared,
                        &mut timeline,
                        &mut pending,
                        &mut last_output,
                        &mut frame_index,
                    );
                    // The program timeline restarts at zero. A streaming sink
                    // keeps its client and drops only its encoder, so the next
                    // fragment is encoded afresh on the same connection. The
                    // seek target lets it start the source's audio here too.
                    let start_seconds = target_pts.max(0) as f64 / 1_000_000_000.0;
                    for sink in sinks.iter_mut() {
                        sink.discontinuity(start_seconds);
                    }
                    {
                        let mut inner = lock(&shared);
                        inner.last_error = None;
                        inner.master_sample = Some(request.master_sample);
                        inner.master_at = Some(Instant::now());
                        inner.rate = request.rate;
                    }
                    last_master = Some(request.master_sample);
                    master_mode = true;
                    present_first_after_seek = true;
                    // A paused run presents exactly one frame at the new
                    // position before it idles; a running one returns to the
                    // top exactly as before.
                    if paused_at_seek {
                        present_once = true;
                    } else {
                        continue;
                    }
                }
                Err(error) => {
                    let mut inner = lock(&shared);
                    inner.last_error = Some(format!(
                        "seek to {} ms failed: {error}",
                        target_pts / 1_000_000
                    ));
                }
            }
        }

        let (pipeline_generation, sink_generation, overlay_generation, new_sinks) = {
            let inner = lock(&shared);
            (
                inner.pipeline_generation,
                inner.sink_generation,
                inner.overlay_generation,
                inner.sinks.clone(),
            )
        };

        // A record request applies before the next frame: a start waits for
        // that frame's shape, a stop closes the file before anything else is
        // written to it.
        let record_command = {
            let mut inner = lock(&shared);
            inner.record_command.take()
        };
        match record_command {
            Some(RecordCommand::Start(request)) => {
                finalize_recording(&shared, &mut recorder, &mut pending_record);
                publish_record_request(&shared, &request);
                // Seed the recorder with the frame the program is showing
                // (the paused or seeked frame), so a bounce picture starts
                // exactly where its printed audio does. With no frame yet,
                // wait for the first one as before.
                match last_output.clone() {
                    Some(mut held) => {
                        if let Some(overlay) = overlay.as_deref() {
                            overlay.apply(&mut held);
                        }
                        let config = RecordConfig {
                            path: request.path.clone(),
                            crf: request.crf,
                            width: held.width(),
                            height: held.height(),
                            fps: mixer.program_info().fps,
                        };
                        match RecordSink::spawn(&config) {
                            Ok(mut active) => {
                                let written = active.write(&held);
                                {
                                    let mut inner = lock(&shared);
                                    inner.record.on = written.is_ok();
                                    inner.record.path = Some(active.path().to_path_buf());
                                    inner.record.frames = active.frames();
                                    inner.record.width = active.width();
                                    inner.record.height = active.height();
                                    inner.record.error = written.err().map(|e| e.to_string());
                                }
                                recorder = Some(active);
                            }
                            Err(error) => {
                                let mut inner = lock(&shared);
                                inner.record.on = false;
                                inner.record.error = Some(error.to_string());
                            }
                        }
                    }
                    None => {
                        pending_record = Some(request);
                    }
                }
            }
            Some(RecordCommand::Stop) => {
                finalize_recording(&shared, &mut recorder, &mut pending_record);
            }
            None => {}
        }

        // A broadcast quality change applies between frames. Only the MJPEG
        // encoder is dropped; the listener, the port and the viewers stay.
        let broadcast_quality = {
            let mut inner = lock(&shared);
            inner.broadcast_quality.take()
        };
        if let Some(profile) = broadcast_quality {
            let mut applied = false;
            for sink in sinks.iter_mut() {
                if sink.set_broadcast_profile(profile) {
                    applied = true;
                }
            }
            if applied {
                let mut inner = lock(&shared);
                for status in inner.sink_status.iter_mut() {
                    if status.name == "broadcast" {
                        status.profile = Some(profile);
                    }
                }
            }
        }

        if pipeline_generation != seen_pipeline {
            let (new_pipeline, new_geometry, new_timeline) = {
                let inner = lock(&shared);
                (
                    inner.video_plan.pipeline(),
                    inner.video_plan.geometry.clone(),
                    TimelineStage::new(inner.video_plan.timeline.clone().unwrap_or_default()),
                )
            };
            pipeline = new_pipeline;
            geometry = new_geometry;
            // A live replan can change the timeline as well as the inserts; the
            // sinks and the decoder stay bound, so only this stage is rebuilt.
            timeline = new_timeline;
            seen_pipeline = pipeline_generation;
        }

        // The overlay is a cheap `Arc` clone; it is re-read only when the
        // `overlay` command moved the generation, never per frame.
        if overlay_generation != seen_overlay {
            let new_overlay = {
                let inner = lock(&shared);
                inner.overlay.clone()
            };
            overlay = new_overlay;
            seen_overlay = overlay_generation;
        }

        if sink_generation != seen_sinks {
            for sink in sinks.iter_mut() {
                let _ = sink.finish();
            }
            drop(sinks);
            let (sink_width, sink_height) =
                sink_dimensions(geometry.as_ref(), &mixer.program_info());
            let mux_audio = {
                let inner = lock(&shared);
                inner.mux_audio
            };
            match build_sinks(
                &new_sinks,
                &mixer.program_info(),
                if mux_audio {
                    current_spec.as_ref().and_then(SourceSpec::audio_path)
                } else {
                    None
                },
                (sink_width, sink_height),
                current_spec.as_ref().and_then(SourceSpec::max_height),
            ) {
                Ok((new_sinks, new_status)) => {
                    sinks = new_sinks;
                    let mut inner = lock(&shared);
                    inner.sink_status = new_status;
                    // A new plan starts a new timeline run.
                    timeline =
                        TimelineStage::new(inner.video_plan.timeline.clone().unwrap_or_default());
                    geometry = inner.video_plan.geometry.clone();
                    seen_sinks = sink_generation;
                    drop(inner);
                    last_output = None;
                    frame_index = 0;
                }
                Err(message) => {
                    finalize_recording(&shared, &mut recorder, &mut pending_record);
                    finish_worker(&shared, frames, Some(message));
                    return;
                }
            }
        }

        // A queued switch is the only source change a live run accepts. The
        // target is built on this thread, so a failure is a recorded error, not
        // the end of the program.
        let switch = {
            let mut inner = lock(&shared);
            inner.switch_request.take()
        };
        if let Some(request) = switch {
            match build_source(&request.source, &time, &publish, &cameras) {
                Ok(target) => {
                    let name = request.source.display_name().to_string();
                    let transition = request.transition.resolve(&mixer.program_info().fps);
                    if request.at_end {
                        // The next episode: hold it and cut at A's own end. The
                        // current program stays the one to keep alive until then.
                        mixer.queue_next(target, name);
                        queued_spec = Some(request.source.clone());
                    } else {
                        queued_spec = None;
                        // This is now the program the worker should keep alive
                        // if its decoder fails, whether a cut or a blend.
                        current_spec = Some(request.source.clone());
                        if transition.kind == TransitionKind::Cut {
                            mixer.queue_cut(target, name);
                        } else {
                            mixer.begin_transition(target, name, transition);
                        }
                    }
                    let mut inner = lock(&shared);
                    inner.last_error = None;
                }
                Err(message) => {
                    let mut inner = lock(&shared);
                    inner.last_error = Some(format!(
                        "switching to {} failed: {message}",
                        request.source.display_name()
                    ));
                }
            }
        }

        // A paused run keeps its decoder, encoder, sinks, pending frame and
        // last output exactly as they are: it only stops asking for frames.
        // The browser keeps showing the frame it already has. A seek that
        // arrived while paused sets `present_once` so the new position is shown
        // once before the graph goes quiet again.
        let paused = {
            let inner = lock(&shared);
            inner.paused
        };
        if paused && !present_once {
            was_paused = true;
            if !sleep_until(Instant::now() + Duration::from_millis(25), &stop) {
                break;
            }
            continue;
        }
        if !paused && was_paused {
            // Leaving pause: restart pacing now and forget the last master
            // sample so the held frame neither bursts nor looks backward. No
            // read-ahead here: a paused viewer keeps the buffer it already had,
            // and a burst on every resume would grow it without bound.
            was_paused = false;
            deadline = Instant::now();
            last_master = None;
        }
        present_once = false;

        let tick = match pending.take() {
            Some(tick) => tick,
            None => match mixer.next_frame() {
                Ok(Some(tick)) => {
                    // A decoded frame proves the source is healthy again.
                    decoder_attempts = 0;
                    tick
                }
                Ok(None) => break,
                Err(error) => match restart_source(
                    &current_spec,
                    &mixer,
                    &last_output,
                    &mut decoder_attempts,
                    &shared,
                    &stop,
                    &time,
                    &publish,
                    &cameras,
                    &error,
                ) {
                    RestartResult::Ready(fresh) => {
                        mixer = fresh;
                        pending = None;
                        frame_index = 0;
                        let plan_timeline = {
                            let inner = lock(&shared);
                            inner.video_plan.timeline.clone().unwrap_or_default()
                        };
                        timeline = TimelineStage::new(plan_timeline);
                        continue;
                    }
                    RestartResult::Stopped => break,
                    RestartResult::Failed(message) => {
                        finalize_recording(&shared, &mut recorder, &mut pending_record);
                        finish_worker(&shared, frames, Some(message));
                        return;
                    }
                },
            },
        };
        let program_info = mixer.program_info();
        if tick.program_changed {
            {
                let mut inner = lock(&shared);
                inner.program_generation = inner.program_generation.saturating_add(1);
            }
            // A queued next program is on air now; it is the decoder the worker
            // keeps alive if its own source later fails.
            if let Some(spec) = queued_spec.take() {
                current_spec = Some(spec);
            }
            // The one-shot timeline belongs to one program; a new program
            // starts its own freeze/crossfade/wipe run.
            let plan_timeline = {
                let inner = lock(&shared);
                inner.video_plan.timeline.clone().unwrap_or_default()
            };
            timeline = TimelineStage::new(plan_timeline);
        }
        publish_program(
            &shared,
            &mixer,
            &mut published_name,
            &mut published_transition,
        );
        let mut frame = tick.frame;

        // The master clock is read every frame, so a `clock` update takes
        // effect on the next one without restarting the worker. A backward jump
        // (a seek in the audio) re-anchors the source instead of letting its
        // `pts` stay ahead of the master and hold the last frame forever.
        let (master_sample, rate, master_at) = {
            let inner = lock(&shared);
            (inner.master_sample, inner.rate, inner.master_at)
        };
        // The supervisor publishes the audio engine's sample about five times a
        // second. Between updates the master keeps advancing with the wall
        // clock, or a 30 fps picture would be released only at the poll rate.
        let master_sample = master_sample.map(|sample| match master_at {
            Some(at) => estimated_master(sample, at, rate, Instant::now()),
            None => sample,
        });
        if let Some(master) = master_sample {
            master_mode = true;
            let samples_per_frame = frame_samples(&program_info.fps, rate);
            if let Some(seek_pts) = last_master
                .and_then(|previous| backward_seek(previous, master, rate, samples_per_frame))
            {
                match mixer.seek_to(seek_pts) {
                    Ok(()) => {
                        // The frame just decoded belongs to the old position.
                        queued_spec = None;
                        reset_after_seek(
                            &shared,
                            &mut timeline,
                            &mut pending,
                            &mut last_output,
                            &mut frame_index,
                        );
                        {
                            let mut inner = lock(&shared);
                            inner.last_error = None;
                        }
                        last_master = Some(master);
                        present_first_after_seek = true;
                        continue;
                    }
                    Err(error) => {
                        // The source cannot follow the clock backward. Record it
                        // once and let the existing hold keep the last frame; the
                        // updated `last_master` stops a retry every iteration.
                        let mut inner = lock(&shared);
                        inner.last_error = Some(format!(
                            "backward seek to {} ms failed: {error}",
                            seek_pts / 1_000_000
                        ));
                    }
                }
            }
            last_master = Some(master);
            let target = pts_ns_to_samples(frame.pts(), rate);
            let decision = seek_aware_clock_decision(
                clock_decision(target, master, samples_per_frame),
                &mut present_first_after_seek,
            );
            match decision {
                ClockDecision::Hold => {
                    pending = Some(MixerFrame {
                        frame,
                        program_changed: false,
                    });
                    if !sleep_until(Instant::now() + Duration::from_millis(2), &stop) {
                        break;
                    }
                    continue;
                }
                // Too old to show: advance without touching the sinks.
                ClockDecision::Drop => continue,
                ClockDecision::Present => {}
            }
        } else {
            // With no master there is no position to compare against, so the
            // next master sample must not be read as a jump from a stale one.
            last_master = None;
            if master_mode {
                // Back on the wall clock: restart the deadline so the frames held
                // behind the master do not burst out at once, but keep the plan's
                // read-ahead so a fresh (post-seek) source refills the viewer.
                master_mode = false;
                deadline = readahead_deadline(Instant::now(), readahead);
            }
        }

        if let Some(plan) = &geometry {
            frame = match plan.apply(frame) {
                Ok(frame) => frame,
                Err(error) => {
                    finalize_recording(&shared, &mut recorder, &mut pending_record);
                    finish_worker(&shared, frames, Some(format!("geometry: {error}")));
                    return;
                }
            };
        }

        pipeline.apply(&mut frame);

        // The timeline runs after the effects because it may blend the final
        // pixels of two frames. `None` means the caller repeats the last frame
        // it wrote; if there is no such frame yet, this frame is simply paced
        // without a write.
        let current_pts = frame.pts();
        let context = FrameContext::from_pts_ns(current_pts, rate, frame_index);
        frame_index = frame_index.saturating_add(1);
        // A fresh timeline output moves straight into `last_output`; remembering
        // it used to clone every frame (about 3.7 MB at 720p) for the worker's
        // own repeat. `last_output` stays pre-overlay: the hold repeat and a
        // recording seed apply the overlay themselves, so baking it in here
        // would composite it twice. The sinks therefore read `last_output`
        // itself when no overlay is in force, and a clone only where a copy
        // is genuinely required: a held repeat (which needs its own `pts`) or
        // an overlay composite (which must not mutate `last_output`).
        let fresh_output = timeline.apply(frame, &context);
        let is_fresh = fresh_output.is_some();
        if let Some(output) = fresh_output {
            last_output = Some(output);
        }
        let presented_copy: Option<Frame> = if is_fresh && overlay.is_none() {
            None
        } else {
            last_output.as_ref().map(|previous| {
                let mut presented = previous.clone();
                if !is_fresh {
                    presented.set_pts(current_pts);
                }
                // The overlay is the last stage: it lands on the frame every
                // sink writes, including a frame the timeline held from an
                // earlier iteration.
                if let Some(overlay) = overlay.as_deref() {
                    overlay.apply(&mut presented);
                }
                presented
            })
        };
        let presented: Option<&Frame> = if is_fresh && overlay.is_none() {
            last_output.as_ref()
        } else {
            presented_copy.as_ref()
        };

        if let Some(frame) = presented {
            // A recording starts lazily: this is the frame the sinks are
            // about to see, so its size is the output size and the program's
            // rate is known. A failure stays in the recording status and the
            // preview keeps running.
            if recorder.is_none() {
                if let Some(request) = pending_record.take() {
                    let config = RecordConfig {
                        path: request.path,
                        crf: request.crf,
                        width: frame.width(),
                        height: frame.height(),
                        fps: program_info.fps,
                    };
                    match RecordSink::spawn(&config) {
                        Ok(active) => {
                            {
                                let mut inner = lock(&shared);
                                inner.record.on = true;
                                inner.record.path = Some(active.path().to_path_buf());
                                inner.record.frames = 0;
                                inner.record.width = active.width();
                                inner.record.height = active.height();
                                inner.record.error = None;
                            }
                            recorder = Some(active);
                        }
                        Err(error) => {
                            let mut inner = lock(&shared);
                            inner.record.on = false;
                            inner.record.error = Some(error.to_string());
                        }
                    }
                }
            }

            let mut failure = None;
            for sink in sinks.iter_mut() {
                if let Err(error) = sink.write(frame) {
                    failure = Some(error.to_string());
                    break;
                }
            }
            if let Some(message) = failure {
                for sink in sinks.iter_mut() {
                    let _ = sink.finish();
                }
                finalize_recording(&shared, &mut recorder, &mut pending_record);
                finish_worker(&shared, frames, Some(message));
                return;
            }

            // The recorder sees the same final frame as the sinks, after the
            // overlay. A write failure closes the file and is reported; the
            // preview is untouched.
            let record_failure = match recorder.as_mut() {
                Some(active) => active.write(frame).err(),
                None => None,
            };
            if let Some(error) = record_failure {
                let message = error.to_string();
                if let Some(mut failed) = recorder.take() {
                    let path = failed.path().to_path_buf();
                    let written = failed.frames();
                    let width = failed.width();
                    let height = failed.height();
                    let _ = failed.finish();
                    let mut inner = lock(&shared);
                    inner.record.on = false;
                    inner.record.path = Some(path);
                    inner.record.frames = written;
                    inner.record.width = width;
                    inner.record.height = height;
                    inner.record.error = Some(message);
                }
            }

            frames += 1;
            {
                let mut inner = lock(&shared);
                inner.frames = frames;
                if let Some(active) = recorder.as_ref() {
                    inner.record.frames = active.frames();
                }
            }
        }

        // With no master sample a monotonic deadline paces the graph to the
        // plan's rate. In master mode the next iteration re-reads the clock and
        // holds or drops, so a frame duration is never slept blindly.
        if master_sample.is_none() {
            deadline += frame_duration(&program_info.fps);
            if !sleep_until(deadline, &stop) {
                break;
            }
        }
    }

    for sink in sinks.iter_mut() {
        let _ = sink.finish();
    }
    finalize_recording(&shared, &mut recorder, &mut pending_record);
    finish_worker(&shared, frames, None);
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{PixelFormat, PreviewHeader, MAX_SPEED, PREVIEW_HEADER_LEN};
    use std::fs;
    use std::io::Read;
    use std::net::{Ipv4Addr, TcpStream};
    use std::time::{SystemTime, UNIX_EPOCH};

    /// A unique directory under the system temp directory.
    fn temp_dir(label: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|duration| duration.as_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir().join(format!(
            "jawn-video-serve-{label}-{}-{nanos}",
            std::process::id()
        ));
        let _ = fs::create_dir_all(&path);
        path
    }

    /// Parse a reply line; the unit tests may panic on a malformed reply.
    fn reply(line: &str) -> Value {
        serde_json::from_str(line).expect("reply is one JSON object")
    }

    #[test]
    fn a_switch_queued_for_the_end_starts_the_next_program() {
        let dir = temp_dir("queue");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 2},
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");
        let started = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"start"}"#,
        ));
        assert_eq!(started["ok"], 1, "start reply: {started}");
        let queued = reply(&handle_line(
            &mut engine,
            &json!({
                "cmd": "video",
                "action": "switch",
                "when": "end",
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 2}
            })
            .to_string(),
        ));
        assert_eq!(queued["ok"], 1, "queue reply: {queued}");
        assert_eq!(queued["queued"], true);
        assert_eq!(queued["when"], "end");

        // Both programs' frames are written on one run: the first ends, the
        // queued next continues the same stream two frames later.
        let deadline = Instant::now() + Duration::from_secs(4);
        let mut frames = 0;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            frames = status["frames"].as_u64().unwrap_or(0);
            if frames >= 4 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(frames, 4, "the queued program follows the first");
        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["program_generation"], 1, "the cut is reported");
        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1);
    }

    #[test]
    fn a_silent_source_is_retimed_and_an_audio_source_is_not() {
        let silent = SourceSpec::Test {
            width: 4,
            height: 4,
            fps: FrameRate::hz(30),
            frames: Some(10),
        };
        let audio = SourceSpec::Ffmpeg {
            path: PathBuf::from("/tmp/movie.mp4"),
            width: 4,
            height: 4,
            fps: FrameRate::hz(30),
            scale: false,
            max_height: None,
            max_fps: None,
        };
        let fast = TimePlan::new(200, TimeMode::Nearest);
        assert!(should_retime(&silent, &fast));
        assert!(!should_retime(&audio, &fast), "audio keeps real time");
        assert!(!should_retime(&silent, &TimePlan::default()));
    }

    #[test]
    fn a_blend_transition_parses_its_mode_and_refuses_an_unknown_one() {
        let object = json!({
            "transition": {"kind": "blend", "mode": "multiply", "duration": 4}
        });
        let map = object.as_object().expect("object");
        let transition = parse_transition(map).expect("a blend transition");
        assert_eq!(transition.kind, TransitionKind::Blend);
        assert_eq!(transition.mode, BlendMode::Multiply);
        assert_eq!(transition.duration_frames, Some(4));

        let normal = json!({"transition": {"kind": "blend"}});
        let transition = parse_transition(normal.as_object().expect("object"))
            .expect("a blend with no mode is normal");
        assert_eq!(transition.mode, BlendMode::Normal);

        let bad = json!({"transition": {"kind": "blend", "mode": "sparkle"}});
        let error = parse_transition(bad.as_object().expect("object")).expect_err("unknown mode");
        assert!(error.contains("unknown blend mode"), "{error}");
    }

    #[test]
    fn status_before_start_is_ok_and_not_running() {
        let mut engine = Engine::new();
        let value = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(value["ok"], 1);
        assert_eq!(value["running"], false);
        assert_eq!(value["frames"], 0);
        assert_eq!(value["inserts"], json!([]));
        assert_eq!(value["geometry"], json!([]));
        assert_eq!(value["timeline"], json!([]));
        assert!(
            value["end_reason"].is_null(),
            "a fresh engine has no end reason: {value}"
        );
    }

    #[test]
    fn status_reports_the_process_pid_and_protocol_1() {
        let mut engine = Engine::new();
        let value = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(value["pid"], std::process::id(), "status pid: {value}");
        assert_eq!(value["protocol"], 1, "status protocol: {value}");
    }

    #[test]
    fn the_first_frame_after_a_seek_is_presented_even_when_the_master_passed_it() {
        // No seek pending: an old frame still drops.
        let mut pending = false;
        assert_eq!(
            seek_aware_clock_decision(ClockDecision::Drop, &mut pending),
            ClockDecision::Drop
        );
        assert!(!pending);

        // A hold keeps the flag: nothing has been presented yet.
        let mut pending = true;
        assert_eq!(
            seek_aware_clock_decision(ClockDecision::Hold, &mut pending),
            ClockDecision::Hold
        );
        assert!(pending, "a hold must not consume the seek landing frame");

        // The landing frame is presented once, and the flag is spent.
        assert_eq!(
            seek_aware_clock_decision(ClockDecision::Drop, &mut pending),
            ClockDecision::Present
        );
        assert!(!pending, "presenting the landing frame spends the flag");
        assert_eq!(
            seek_aware_clock_decision(ClockDecision::Drop, &mut pending),
            ClockDecision::Drop,
            "later frames resync by dropping as usual"
        );

        // A landing frame the master has not passed is a plain present and
        // also spends the flag.
        let mut pending = true;
        assert_eq!(
            seek_aware_clock_decision(ClockDecision::Present, &mut pending),
            ClockDecision::Present
        );
        assert!(!pending);
    }

    #[test]
    fn a_clean_finish_marks_eof_and_clears_a_recovered_restart_error() {
        let engine = Engine::new();
        {
            let mut inner = lock(&engine.shared);
            inner.running = true;
            inner.last_error = Some("source error: restarted the decoder at 12000 ms".to_string());
        }
        finish_worker(&engine.shared, 7, None);
        let status = reply(&status_command(&engine));
        assert_eq!(status["running"], false);
        assert_eq!(status["end_reason"], "eof");
        assert!(
            status["last_error"].is_null(),
            "a clean finish clears the recovered restart error: {status}"
        );
        assert_eq!(status["frames"], 7);
    }

    #[test]
    fn a_failed_finish_marks_error_and_keeps_the_message() {
        let engine = Engine::new();
        {
            let mut inner = lock(&engine.shared);
            inner.running = true;
        }
        finish_worker(&engine.shared, 0, Some("decoder failed".to_string()));
        let status = reply(&status_command(&engine));
        assert_eq!(status["running"], false);
        assert_eq!(status["end_reason"], "error");
        assert_eq!(status["last_error"], "decoder failed");
    }

    #[test]
    fn a_new_plan_clears_the_previous_end_reason() {
        let mut engine = Engine::new();
        {
            let mut inner = lock(&engine.shared);
            inner.end_reason = Some("eof".to_string());
        }
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 30},
                "sinks": [{"kind": "png", "dir": temp_dir("end-reason").to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");
        let status = reply(&status_command(&engine));
        assert!(
            status["end_reason"].is_null(),
            "a new plan forgets the previous run's end: {status}"
        );
    }

    #[test]
    fn a_test_source_writes_png_frames_and_stops() {
        let dir = temp_dir("png");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 30},
                "inserts": [{"name": "brightness", "controls": {"level": 10}}],
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");

        let started = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"start"}"#,
        ));
        assert_eq!(started["ok"], 1, "start reply: {started}");

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut frames = 0;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            frames = status["frames"].as_u64().unwrap_or(0);
            if frames >= 2 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(frames >= 2, "the worker wrote {frames} frame(s)");

        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1);
        assert_eq!(stopped["running"], false);

        let mut pngs = 0;
        for entry in fs::read_dir(&dir).expect("read the temp dir") {
            let entry = entry.expect("a directory entry");
            if entry
                .path()
                .extension()
                .map(|extension| extension == "png")
                .unwrap_or(false)
            {
                pngs += 1;
            }
        }
        assert!(pngs >= 2, "expected at least two PNGs, found {pngs}");

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["running"], false);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_stop_that_times_out_keeps_the_worker_for_a_retry() {
        let mut engine = Engine::new();
        {
            let mut inner = lock(&engine.shared);
            inner.running = true;
        }
        // A wedged worker: it only finishes when the test releases it.
        let (release, released) = std::sync::mpsc::channel::<()>();
        engine.worker = Some(thread::spawn(move || {
            let _ = released.recv();
        }));

        let refused = reply(&stop_command_within(
            &mut engine,
            Duration::from_millis(100),
        ));
        assert_eq!(refused["ok"], 0, "timed-out stop: {refused}");
        assert!(refused["error"]
            .as_str()
            .unwrap_or("")
            .contains("did not stop in time"));
        assert!(engine.worker.is_some(), "the handle goes back for a retry");
        {
            let inner = lock(&engine.shared);
            assert!(inner.running, "still running while the worker is wedged");
        }
        assert!(engine.is_running());
        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["running"], true, "status stays truthful: {status}");

        // Released, a retry stops it on the fast path, exactly as before.
        release.send(()).expect("release the wedged worker");
        let stopped = reply(&stop_command_within(&mut engine, Duration::from_secs(2)));
        assert_eq!(stopped["ok"], 1, "retry stop: {stopped}");
        assert_eq!(stopped["running"], false);
        assert!(engine.worker.is_none(), "the joined handle is gone");
        assert!(!lock(&engine.shared).running);
    }

    #[test]
    fn a_param_clamps_and_bypass_moves() {
        let dir = temp_dir("param");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "fps": 30, "frames": 1},
                "inserts": [
                    {"name": "brightness", "controls": {"level": 50}},
                    {"name": "sharpen", "controls": {"amount": 10}}
                ],
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);

        let changed = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"param","target":"video","name":"brightness.level","value":400}"#,
        ));
        assert_eq!(changed["ok"], 1, "param reply: {changed}");
        assert_eq!(changed["value"], 255, "brightness.level is clamped to 255");

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["controls"][0]["controls"]["level"], 255);

        let bypassed = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"param","target":"video","name":"sharpen.bypass","value":true}"#,
        ));
        assert_eq!(bypassed["ok"], 1);
        assert_eq!(bypassed["bypass"], true);
        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["controls"][1]["bypass"], true);

        let missing = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"param","target":"video","name":"nope.level","value":1}"#,
        ));
        assert_eq!(missing["ok"], 0);
        assert!(missing["error"].as_str().unwrap_or("").contains("nope"));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_plan_is_repaired_before_it_is_stored() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "fps": 30, "frames": 1},
                "inserts": [
                    {"name": "not_an_effect"},
                    {"name": "blur", "controls": {"radius": 999}}
                ]
            }
        })
        .to_string();
        let value = reply(&handle_line(&mut engine, &plan));
        assert_eq!(value["ok"], 1);
        assert_eq!(value["inserts"], json!(["blur"]));
        assert_eq!(value["dropped"][0]["name"], "not_an_effect");
        assert_eq!(value["clamped"][0]["control"], "radius");
        assert_eq!(value["clamped"][0]["to"], 64);
    }

    #[test]
    fn a_plan_refuses_a_zero_max_height() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "fps": 30, "frames": 1},
                "max_height": 0
            }
        })
        .to_string();
        let refused = reply(&handle_line(&mut engine, &plan));
        assert_eq!(refused["ok"], 0, "zero cap: {refused}");
        assert!(refused["error"]
            .as_str()
            .unwrap_or("")
            .contains("max_height"));
    }

    #[test]
    fn a_test_source_without_frames_is_open_ended() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {"source": {"kind": "test", "width": 4, "height": 4, "fps": 30}}
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");
        match engine.source.as_ref() {
            Some(SourceSpec::Test { frames, .. }) => {
                assert_eq!(*frames, None, "no frames field means open-ended");
            }
            other => panic!("expected a test source: {other:?}"),
        }

        // An explicit count stays finite, unchanged.
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {"source": {"kind": "test", "width": 4, "height": 4, "fps": 30, "frames": 7}}
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        match engine.source.as_ref() {
            Some(SourceSpec::Test { frames, .. }) => assert_eq!(*frames, Some(7)),
            other => panic!("expected a test source: {other:?}"),
        }
    }

    #[test]
    fn oversized_source_dimensions_are_refused() {
        // The ceiling itself, at and over each edge.
        assert!(validate_dimensions(1, 1).is_ok());
        assert!(
            validate_dimensions(16_384, 4_096).is_ok(),
            "exactly the cap"
        );
        assert!(
            validate_dimensions(8_192, 8_192).is_ok(),
            "exactly the pixels"
        );
        assert!(validate_dimensions(0, 10).is_err());
        let side = validate_dimensions(16_385, 10).expect_err("width over the side cap");
        assert!(side.contains("16384"), "side error names the cap: {side}");
        assert!(
            validate_dimensions(10, 16_385).is_err(),
            "height over the side cap"
        );
        let pixels = validate_dimensions(16_384, 4_097).expect_err("one row over");
        assert!(
            pixels.contains("pixel"),
            "pixel error explains itself: {pixels}"
        );
        assert!(
            validate_dimensions(u32::MAX, u32::MAX).is_err(),
            "the largest header is refused, not wrapped"
        );

        // Every entry path goes through the same ceiling.
        let mut engine = Engine::new();
        for (label, plan) in [
            (
                "test",
                json!({"cmd": "video", "action": "plan", "plan": {
                    "source": {"kind": "test", "width": 16385, "height": 2, "frames": 1}
                }}),
            ),
            (
                "ffmpeg",
                json!({"cmd": "video", "action": "plan", "plan": {
                    "source": {"kind": "ffmpeg", "path": "/nonexistent/clip.mp4",
                               "width": 16384, "height": 8192, "fps": 30}
                }}),
            ),
            (
                "publish",
                json!({"cmd": "video", "action": "plan", "plan": {
                    "sources": {"cam": {"kind": "publish", "width": 16384, "height": 8192}},
                    "source": {"kind": "test", "width": 4, "height": 4, "frames": 1}
                }}),
            ),
        ] {
            let refused = reply(&handle_line(&mut engine, &plan.to_string()));
            assert_eq!(refused["ok"], 0, "{label}: {refused}");
            let error = refused["error"].as_str().unwrap_or("");
            assert!(
                error.contains("16384") || error.contains("pixel"),
                "{label} error names the limit: {error}"
            );
        }
    }

    #[test]
    fn a_max_height_cap_preserves_the_aspect_and_stays_even() {
        // 1080p at a 720 cap is the Music case.
        assert_eq!(capped_dimensions(1920, 1080, 720), (1280, 720));
        // A source already at the cap, or below it, is never upscaled.
        assert_eq!(capped_dimensions(1280, 720, 720), (1280, 720));
        assert_eq!(capped_dimensions(640, 480, 720), (640, 480));
        // Odd inputs are rounded to even dimensions on both axes.
        let (width, height) = capped_dimensions(1919, 1079, 721);
        assert_eq!((width % 2, height % 2), (0, 0));
        assert_eq!(height, 720);
    }

    /// An mp4 fixture of `size` at 30 fps, written by ffmpeg itself.
    fn make_clip(dir: &Path, name: &str, size: &str) -> PathBuf {
        let clip = dir.join(name);
        let status = std::process::Command::new("ffmpeg")
            .args([
                "-y",
                "-f",
                "lavfi",
                "-i",
                &format!("testsrc=size={size}:rate=30:duration=0.5"),
                "-pix_fmt",
                "yuv420p",
            ])
            .arg(&clip)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .expect("run ffmpeg to build the fixture");
        assert!(status.success(), "ffmpeg could not build the fixture");
        clip
    }

    /// An mp4 fixture of `size` at `rate`, written by ffmpeg itself.
    fn make_clip_rate(dir: &Path, name: &str, size: &str, rate: &str) -> PathBuf {
        let clip = dir.join(name);
        let status = std::process::Command::new("ffmpeg")
            .args([
                "-y",
                "-f",
                "lavfi",
                "-i",
                &format!("testsrc=size={size}:rate={rate}:duration=0.5"),
                "-pix_fmt",
                "yuv420p",
            ])
            .arg(&clip)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .expect("run ffmpeg to build the fixture");
        assert!(status.success(), "ffmpeg could not build the fixture");
        clip
    }

    #[test]
    fn a_plan_with_max_height_decodes_and_binds_at_the_cap() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let dir = temp_dir("cap-plan");
        let clip = make_clip(&dir, "cap.mp4", "16x16");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "ffmpeg", "path": clip.to_string_lossy(), "fps": 30},
                "max_height": 8,
                "sinks": []
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");

        match &engine.source {
            Some(SourceSpec::Ffmpeg {
                width,
                height,
                max_height,
                scale,
                ..
            }) => {
                assert_eq!((*width, *height), (8, 8), "the cap shapes the decode");
                assert_eq!(*max_height, Some(8));
                assert!(*scale, "ffmpeg must scale the taller source at decode");
            }
            other => panic!("expected an ffmpeg source, got {other:?}"),
        }

        // The sink binds at the program shape, which is now the capped one.
        let (width, height) = engine.source.as_ref().expect("a source").dimensions();
        assert_eq!(sink_dimensions(None, &test_info(width, height)), (8, 8));

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["max_height"], 8, "status names the cap in force");
        assert!(
            status["hwaccel"].is_object(),
            "status carries the hwaccel object"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_plan_refuses_a_zero_max_fps() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "fps": 30, "frames": 1},
                "max_fps": 0
            }
        })
        .to_string();
        let refused = reply(&handle_line(&mut engine, &plan));
        assert_eq!(refused["ok"], 0, "zero cap: {refused}");
        assert!(refused["error"].as_str().unwrap_or("").contains("max_fps"));
    }

    #[test]
    fn a_plan_with_max_fps_caps_a_60fps_source_to_24() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let dir = temp_dir("fps-cap");
        let clip = make_clip_rate(&dir, "fast.mp4", "16x16", "60");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "ffmpeg", "path": clip.to_string_lossy()},
                "max_fps": 24,
                "sinks": []
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");
        assert_eq!(
            engine.source.as_ref().expect("a source").fps(),
            FrameRate::hz(24)
        );
        assert_eq!(
            engine.source.as_ref().expect("a source").max_fps(),
            Some(24)
        );

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["max_fps"], 24, "status names the cap in force");
        assert_eq!(status["fps"]["numerator"], 24);
        assert_eq!(status["fps"]["denominator"], 1);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_max_fps_cap_keeps_a_2997_source_exact() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let dir = temp_dir("fps-ntsc");
        let clip = make_clip_rate(&dir, "ntsc.mp4", "16x16", "30000/1001");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "ffmpeg", "path": clip.to_string_lossy()},
                "max_fps": 30,
                "sinks": []
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        let source = engine.source.as_ref().expect("a source");
        assert_eq!(source.fps(), FrameRate::new(30_000, 1_001));
        assert_eq!(source.max_fps(), Some(30));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_max_fps_cap_leaves_a_480p_source_at_its_own_size() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let dir = temp_dir("fps-480p");
        let clip = make_clip_rate(&dir, "sd.mp4", "640x480", "30");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "ffmpeg", "path": clip.to_string_lossy()},
                "max_fps": 24,
                "sinks": []
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        match &engine.source {
            Some(SourceSpec::Ffmpeg {
                width,
                height,
                max_height,
                max_fps,
                scale,
                ..
            }) => {
                assert_eq!((*width, *height), (640, 480), "the rate cap never resizes");
                assert_eq!(*max_height, None);
                assert_eq!(*max_fps, Some(24));
                assert!(!*scale, "no decode scale is added for a rate cap");
            }
            other => panic!("expected an ffmpeg source, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_timeline_plan_ignores_the_max_fps_cap() {
        // A timeline owns which frame is due, so a decode-time drop would fight
        // it. The plan is accepted; the cap simply does not reach the source.
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let dir = temp_dir("fps-timeline");
        let clip = make_clip_rate(&dir, "plain.mp4", "16x16", "60");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "ffmpeg", "path": clip.to_string_lossy()},
                "max_fps": 24,
                "timeline": {"ops": [{"name": "freeze", "controls": {"frames": 3}}]}
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");
        let source = engine.source.as_ref().expect("a source");
        assert_eq!(source.max_fps(), None, "the timeline owns the rate");
        assert_eq!(
            source.fps(),
            FrameRate::hz(60),
            "the source rate is untouched"
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_plan_with_geometry_ignores_the_max_height_cap() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let dir = temp_dir("cap-geometry");
        let clip = make_clip(&dir, "geom.mp4", "16x16");
        let mut engine = Engine::new();
        // A full-frame crop only validates against the uncapped source: if the
        // cap had been applied first, the picture would be 8x8 and the plan
        // would be refused.
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "ffmpeg", "path": clip.to_string_lossy(), "fps": 30},
                "max_height": 8,
                "geometry": {"ops": [
                    {"name": "crop", "controls": {"x": 0, "y": 0, "width": 16, "height": 16}}
                ]},
                "sinks": []
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "geometry wins: {planned}");
        assert_eq!(planned["geometry"], json!(["crop"]));

        match &engine.source {
            Some(SourceSpec::Ffmpeg {
                width,
                height,
                max_height,
                scale,
                ..
            }) => {
                assert_eq!((*width, *height), (16, 16), "the source keeps its own size");
                assert_eq!(*max_height, None, "the cap is not in force");
                assert!(!*scale, "no decode scale is added");
            }
            other => panic!("expected an ffmpeg source, got {other:?}"),
        }
        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert!(status["max_height"].is_null(), "status names no cap");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_unprobed_hwaccel_status_names_no_encoder() {
        // The Music and Studio routes poll status often, so the shape when the
        // cache is empty must not force a probe: it says `unprobed`.
        assert_eq!(
            hwaccel_json(None),
            json!({"encoder": "unprobed", "probed": false})
        );
        assert_eq!(
            hwaccel_json(Some(crate::HwEncoder::Vaapi)),
            json!({"encoder": "vaapi", "probed": true})
        );
        assert_eq!(
            hwaccel_json(Some(crate::HwEncoder::Software)),
            json!({"encoder": "software", "probed": true})
        );
    }

    #[test]
    fn a_plan_reports_geometry_and_timeline_names() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 1},
                "inserts": [{"name": "grayscale"}],
                "geometry": {"ops": [
                    {"name": "crop", "controls": {"x": 0, "y": 0, "width": 4, "height": 4}}
                ]},
                "timeline": {"ops": [
                    {"name": "freeze", "controls": {"frames": 3}}
                ]}
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");
        assert_eq!(planned["geometry"], json!(["crop"]));
        assert_eq!(planned["timeline"], json!(["freeze"]));

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["geometry"], json!(["crop"]));
        assert_eq!(status["timeline"], json!(["freeze"]));
    }

    #[test]
    fn an_unknown_geometry_or_timeline_op_is_refused() {
        let mut engine = Engine::new();
        let geometry = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "fps": 30, "frames": 1},
                "geometry": {"ops": [{"name": "bogus"}]}
            }
        })
        .to_string();
        let refused = reply(&handle_line(&mut engine, &geometry));
        assert_eq!(refused["ok"], 0, "geometry reply: {refused}");
        assert!(refused["error"]
            .as_str()
            .unwrap_or("")
            .contains("unknown geometry op"));

        let timeline = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "fps": 30, "frames": 1},
                "timeline": {"ops": [{"name": "bogus"}]}
            }
        })
        .to_string();
        let refused = reply(&handle_line(&mut engine, &timeline));
        assert_eq!(refused["ok"], 0, "timeline reply: {refused}");
        assert!(refused["error"]
            .as_str()
            .unwrap_or("")
            .contains("unknown timeline op"));
    }

    #[test]
    fn an_oversized_geometry_is_refused_with_a_sentence() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 320, "height": 240, "fps": 30, "frames": 1},
                "geometry": {"ops": [
                    {"name": "scale", "controls": {
                        "width": 16384, "height": 16384, "mode": "stretch"
                    }}
                ]}
            }
        })
        .to_string();
        let refused = reply(&handle_line(&mut engine, &plan));
        assert_eq!(refused["ok"], 0, "oversized reply: {refused}");
        let error = refused["error"].as_str().unwrap_or("");
        assert!(error.contains("geometry"), "error names the stage: {error}");
        assert!(
            error.contains("bytes") || error.contains("large"),
            "error explains the size: {error}"
        );
    }

    #[test]
    fn a_replan_needs_a_loaded_plan() {
        let mut engine = Engine::new();
        let replied = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"replan","plan":{"inserts":[{"name":"grayscale"}]}}"#,
        ));
        assert_eq!(replied["ok"], 0, "replan reply: {replied}");
        assert!(replied["error"]
            .as_str()
            .unwrap_or("")
            .contains("no video plan is loaded"));
    }

    #[test]
    fn a_time_stage_parses_clamps_and_replans_as_a_rebind() {
        let parse = |value: Value| parse_time(value.as_object().expect("object"));
        assert_eq!(parse(json!({})), Ok(None));
        assert_eq!(parse(json!({"time": null})), Ok(None));
        assert_eq!(
            parse(json!({"time": {"speed": 100}})),
            Ok(None),
            "real time is the identity"
        );
        let half = parse(json!({"time": {"speed": 50, "mode": "blend"}}))
            .expect("a half-speed blend")
            .expect("a stage");
        assert_eq!(half.speed, 50);
        assert_eq!(half.mode, TimeMode::Blend);
        let clamped = parse(json!({"time": {"speed": 9999}}))
            .expect("a clamped speed")
            .expect("a stage");
        assert_eq!(clamped.speed, MAX_SPEED);
        assert!(parse(json!({"time": {"speed": 50, "mode": "sparkle"}})).is_err());

        // A live run accepts a colour replan but refuses a speed change with
        // `rebind`, because the source wrapper must be rebuilt.
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 600},
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );
        let speed = json!({
            "cmd": "video",
            "action": "replan",
            "plan": {"time": {"speed": 200, "mode": "nearest"}}
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &speed));
        assert_eq!(replied["ok"], 1);
        assert_eq!(replied["rebind"], true, "a speed change needs a restart");
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"stop"}"#
            ))["ok"],
            1
        );
    }

    #[test]
    fn a_retimed_test_pattern_writes_the_shortened_frame_count() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "fps": 10, "frames": 10},
                "time": {"speed": 200, "mode": "nearest"},
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &plan));
        assert_eq!(replied["ok"], 1, "plan reply: {replied}");
        assert_eq!(replied["time"], json!({"speed": 200, "mode": "nearest"}));
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );
        let deadline = Instant::now() + Duration::from_secs(4);
        let mut frames = 0;
        let mut running = true;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            frames = status["frames"].as_u64().unwrap_or(0);
            running = status["running"].as_bool().unwrap_or(false);
            if !running && frames > 0 {
                break;
            }
            thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(frames, 5, "10 source frames at 200% are 5 output frames");
        assert!(!running, "the retimed source ended with the program");
    }

    #[test]
    fn a_same_size_replan_updates_the_live_pipeline_without_rebinding() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 8, "fps": 30, "frames": 600},
                "inserts": [{"name": "brightness", "controls": {"level": 10}}],
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        let started = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"start"}"#,
        ));
        assert_eq!(started["ok"], 1, "start reply: {started}");

        // Wait for the worker to be alive and writing, so this is a genuinely
        // live replan and not a stored-plan edit.
        let deadline = Instant::now() + Duration::from_secs(3);
        let mut frames = 0;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            frames = status["frames"].as_u64().unwrap_or(0);
            if frames >= 1 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(frames >= 1, "the worker wrote {frames} frame(s)");

        let (before_pipeline, before_sinks) = {
            let inner = lock(&engine.shared);
            (inner.pipeline_generation, inner.sink_generation)
        };
        let replan = json!({
            "cmd": "video",
            "action": "replan",
            "plan": {
                "inserts": [{"name": "grayscale"}],
                "geometry": null,
                "timeline": null
            }
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &replan));
        assert_eq!(replied["ok"], 1, "replan reply: {replied}");
        assert_eq!(
            replied["rebind"], false,
            "a same-size replan applies in place"
        );
        assert_eq!(replied["running"], true);
        assert_eq!(replied["inserts"], json!(["grayscale"]));

        let (after_pipeline, after_sinks) = {
            let inner = lock(&engine.shared);
            (inner.pipeline_generation, inner.sink_generation)
        };
        assert_eq!(
            after_pipeline,
            before_pipeline + 1,
            "the pipeline generation moves"
        );
        assert_eq!(after_sinks, before_sinks, "the sinks are not rebound");
        let live_names = {
            let inner = lock(&engine.shared);
            inner
                .video_plan
                .names()
                .iter()
                .map(|name| name.to_string())
                .collect::<Vec<_>>()
        };
        assert_eq!(
            live_names,
            vec!["grayscale".to_string()],
            "the live plan changed"
        );

        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1);
    }

    #[test]
    fn a_live_replan_toggles_the_whole_catalogue_without_stopping_the_picture() {
        // Switching a pedal on and off is the most common live edit. It must
        // rebuild the effect chain in place, keep the decoder/encoder and the
        // stream, and never record an error or stop the worker. This drives the
        // real worker over a test pattern and every new effect at once.
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 16, "height": 12, "fps": 30, "frames": 600},
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );

        let wait_frames = |engine: &mut Engine, at_least: u64| {
            let deadline = Instant::now() + Duration::from_secs(3);
            let mut frames = 0;
            while Instant::now() < deadline {
                let status = reply(&handle_line(engine, r#"{"cmd":"video","action":"status"}"#));
                frames = status["frames"].as_u64().unwrap_or(0);
                if frames >= at_least {
                    return frames;
                }
                thread::sleep(Duration::from_millis(10));
            }
            frames
        };
        let first = wait_frames(&mut engine, 2);
        assert!(first >= 2, "the worker wrote {first} frame(s)");

        let inserts = json!([
            {"name": "lift_gamma_gain", "controls": {"lift": 5, "gamma": -5, "gain": 5, "temperature": 10, "tint": -10}},
            {"name": "duotone", "controls": {"shadow_r": 32, "shadow_g": 48, "shadow_b": 96, "highlight_r": 240, "highlight_g": 176, "highlight_b": 112, "mix": 60}},
            {"name": "lut", "controls": {"preset": 1, "amount": 80}},
            {"name": "bloom", "controls": {"threshold": 180, "radius": 2, "amount": 40, "tint": 30}},
            {"name": "lens_distortion", "controls": {"amount": 20}},
            {"name": "chromatic_aberration", "controls": {"amount": 30}},
            {"name": "gaussian_blur", "controls": {"radius": 2}},
            {"name": "kawase_blur", "controls": {"radius": 2}},
            {"name": "motion_blur", "controls": {"angle": 45, "distance": 4}},
            {"name": "zoom_blur", "controls": {"amount": 30, "cx": 50, "cy": 50}},
            {"name": "unsharp", "controls": {"amount": 40, "radius": 2}},
            {"name": "film_grain", "controls": {"amount": 20, "size": 2}},
            {"name": "glitch", "controls": {"amount": 30, "block": 4}},
            {"name": "crt", "controls": {"curvature": 20, "scanlines": 20, "mask": 20, "jitter": 10}},
            {"name": "pixelate", "controls": {"size": 2}},
            {"name": "halftone", "controls": {"size": 2, "mix": 50}},
            {"name": "transform", "controls": {"x": 5, "y": -5, "zoom": 110, "rotate": 5}},
            {"name": "shape_mask", "controls": {"shape": 1, "x": 10, "y": 10, "width": 80, "height": 80, "feather": 20, "invert": 0}},
            {"name": "trails", "controls": {"count": 3, "decay": 60, "mix": 50}}
        ]);
        let on = json!({
            "cmd": "video",
            "action": "replan",
            "plan": {"inserts": inserts}
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &on));
        assert_eq!(replied["ok"], 1, "replan on reply: {replied}");
        assert_eq!(replied["rebind"], false, "a colour change applies in place");
        assert_eq!(replied["running"], true);
        assert_eq!(replied["inserts"].as_array().map(Vec::len), Some(19));
        let on_frames = wait_frames(&mut engine, first + 2);
        assert!(
            on_frames > first,
            "the picture kept advancing with the pedals on"
        );

        // Every pedal off: a bypassed insert stays in the plan but leaves the
        // pipeline, so this is the same size and also applies in place.
        let off_list = inserts
            .as_array()
            .expect("inserts array")
            .iter()
            .map(|insert| {
                let mut object = insert.as_object().expect("insert object").clone();
                object.insert("bypass".to_string(), json!(true));
                Value::Object(object)
            })
            .collect::<Vec<_>>();
        let off = json!({
            "cmd": "video",
            "action": "replan",
            "plan": {"inserts": off_list}
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &off));
        assert_eq!(replied["ok"], 1, "replan off reply: {replied}");
        assert_eq!(replied["running"], true);
        let off_frames = wait_frames(&mut engine, on_frames + 2);
        assert!(
            off_frames > on_frames,
            "the picture kept advancing with every pedal off"
        );

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["running"], true, "the worker is still running");
        assert!(
            status["last_error"].is_null(),
            "no effect toggle recorded an error: {status}"
        );
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"stop"}"#
            ))["ok"],
            1
        );
    }

    #[test]
    fn a_replan_that_changes_output_dimensions_reports_rebind_and_does_not_apply() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 16, "height": 16, "fps": 30, "frames": 1},
                "inserts": [{"name": "grayscale"}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        let (before_pipeline, before_sinks) = {
            let inner = lock(&engine.shared);
            (inner.pipeline_generation, inner.sink_generation)
        };

        let replan = json!({
            "cmd": "video",
            "action": "replan",
            "plan": {
                "inserts": [{"name": "blur"}],
                "geometry": {"ops": [
                    {"name": "scale", "controls": {"width": 8, "height": 8, "mode": "stretch"}}
                ]}
            }
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &replan));
        assert_eq!(replied["ok"], 1, "replan reply: {replied}");
        assert_eq!(replied["rebind"], true, "a size change needs a fresh sink");
        assert!(replied.get("running").is_none(), "nothing was applied");

        // The stored plan still describes the frame that is on screen.
        assert_eq!(engine.inserts.names(), vec!["grayscale"]);
        assert!(engine.inserts.geometry.is_none());
        let (after_pipeline, after_sinks) = {
            let inner = lock(&engine.shared);
            (inner.pipeline_generation, inner.sink_generation)
        };
        assert_eq!(
            after_pipeline, before_pipeline,
            "the pipeline generation is untouched"
        );
        assert_eq!(after_sinks, before_sinks);
    }

    #[test]
    fn a_live_replan_changes_the_status_names() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 8, "fps": 30, "frames": 600},
                "inserts": [{"name": "brightness", "controls": {"level": 10}}],
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );

        let replan = json!({
            "cmd": "video",
            "action": "replan",
            "plan": {
                "inserts": [{"name": "grayscale"}],
                "timeline": {"ops": [{"name": "freeze", "controls": {"frames": 2}}]}
            }
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &replan));
        assert_eq!(replied["ok"], 1, "replan reply: {replied}");
        assert_eq!(replied["rebind"], false);

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["inserts"], json!(["grayscale"]));
        assert_eq!(status["timeline"], json!(["freeze"]));
        assert_eq!(status["running"], true);

        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1);
    }

    #[test]
    fn a_replan_repairs_and_refuses_like_a_plan() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "fps": 30, "frames": 1},
                "inserts": [{"name": "grayscale"}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);

        // An unknown effect is dropped and a known control is clamped, exactly
        // as `plan` repairs the same array.
        let repaired = json!({
            "cmd": "video",
            "action": "replan",
            "plan": {
                "inserts": [
                    {"name": "not_an_effect"},
                    {"name": "blur", "controls": {"radius": 999}}
                ]
            }
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &repaired));
        assert_eq!(replied["ok"], 1, "replan reply: {replied}");
        assert_eq!(replied["rebind"], false);
        assert_eq!(replied["inserts"], json!(["blur"]));
        assert_eq!(replied["dropped"][0]["name"], "not_an_effect");
        assert_eq!(replied["clamped"][0]["control"], "radius");
        assert_eq!(replied["clamped"][0]["to"], 64);

        // An unknown geometry op is refused with the same sentence as `plan`.
        let bad_geometry = json!({
            "cmd": "video",
            "action": "replan",
            "plan": {"geometry": {"ops": [{"name": "bogus"}]}}
        })
        .to_string();
        let refused = reply(&handle_line(&mut engine, &bad_geometry));
        assert_eq!(refused["ok"], 0, "geometry reply: {refused}");
        assert!(refused["error"]
            .as_str()
            .unwrap_or("")
            .contains("unknown geometry op"));
    }

    #[test]
    fn the_worker_runs_geometry_then_effects_then_timeline() {
        let dir = temp_dir("stages");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 8},
                "geometry": {"ops": [
                    {"name": "crop", "controls": {"x": 0, "y": 0, "width": 4, "height": 4}},
                    {"name": "scale", "controls": {"width": 2, "height": 2, "mode": "fit"}}
                ]},
                "inserts": [{"name": "brightness", "controls": {"level": 5}}],
                "timeline": {"ops": [{"name": "freeze", "controls": {"frames": 2}}]},
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");
        assert_eq!(planned["geometry"], json!(["crop", "scale"]));

        let started = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"start"}"#,
        ));
        assert_eq!(started["ok"], 1, "start reply: {started}");

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut frames = 0;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            frames = status["frames"].as_u64().unwrap_or(0);
            if frames >= 3 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(frames >= 3, "the worker wrote {frames} frame(s)");
        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1);

        let mut pngs = 0;
        for entry in fs::read_dir(&dir).expect("read the temp dir") {
            let entry = entry.expect("a directory entry");
            if entry
                .path()
                .extension()
                .map(|extension| extension == "png")
                .unwrap_or(false)
            {
                pngs += 1;
            }
        }
        assert!(pngs >= 3, "expected at least three PNGs, found {pngs}");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_unknown_command_or_action_is_refused_with_a_sentence() {
        let mut engine = Engine::new();
        let command = reply(&handle_line(&mut engine, r#"{"cmd":"bogus"}"#));
        assert_eq!(command["ok"], 0);
        assert!(command["error"]
            .as_str()
            .unwrap_or("")
            .contains("unknown command"));

        let action = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"bogus"}"#,
        ));
        assert_eq!(action["ok"], 0);
        assert!(action["error"]
            .as_str()
            .unwrap_or("")
            .contains("unknown video action"));
    }

    #[test]
    fn start_before_a_plan_is_refused() {
        let mut engine = Engine::new();
        let value = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"start"}"#,
        ));
        assert_eq!(value["ok"], 0);
        assert!(value["error"]
            .as_str()
            .unwrap_or("")
            .contains("no video plan"));
    }

    #[test]
    fn the_master_clock_holds_presents_and_drops() {
        // A frame targeting sample 1000 lasting 100 samples at 48 kHz. Within
        // one frame duration either side (the P7 clock seam's +/-1 frame
        // tolerance) it presents; more than one frame early it holds and more
        // than one frame late it drops.
        assert_eq!(clock_decision(1000, 999, 100), ClockDecision::Present, "one sample early still presents");
        assert_eq!(clock_decision(1000, 900, 100), ClockDecision::Present, "exactly one frame early presents");
        assert_eq!(clock_decision(1000, 899, 100), ClockDecision::Hold, "more than one frame early holds");
        assert_eq!(clock_decision(1000, 1000, 100), ClockDecision::Present);
        assert_eq!(clock_decision(1000, 1050, 100), ClockDecision::Present);
        assert_eq!(clock_decision(1000, 1100, 100), ClockDecision::Present, "exactly one frame late presents");
        assert_eq!(clock_decision(1000, 1101, 100), ClockDecision::Drop, "more than one frame late drops");
        // A negative preroll clamps its target to zero.
        assert_eq!(clock_decision(-500, 0, 100), ClockDecision::Present);
    }

    #[test]
    fn a_two_source_test_pattern_program_presents_each_frame_within_one_frame_of_the_master() {
        // Two test-pattern sources on one 30 fps timeline at 48 kHz: cam1 is
        // the program for frames 0..=2 and cam2 takes over at frame 3 (a switch
        // on the engine clock). Each source's frame presents anywhere from one
        // frame early to one frame late against the master, holds only when it
        // is more than a frame ahead, and drops only when it is more than a
        // frame behind -- the decision the live preview loop now makes through
        // the P7 clock seam.
        let frame = 1_600u64; // one frame at 30 fps
        let program: [(&str, u64); 6] = [
            ("cam1", 1001),
            ("cam1", 1002),
            ("cam1", 1003),
            ("cam2", 2004),
            ("cam2", 2005),
            ("cam2", 2006),
        ];
        for (index, (cam, target_frame)) in program.iter().enumerate() {
            let target = (*target_frame as i64) * frame as i64;
            for delta in [0i64, frame as i64, -(frame as i64)] {
                assert_eq!(
                    clock_decision(target, (target + delta) as u64, frame),
                    ClockDecision::Present,
                    "{cam} frame {index}: master off by {delta} samples should present"
                );
            }
            assert_eq!(
                clock_decision(target, (target - frame as i64 - 1) as u64, frame),
                ClockDecision::Hold,
                "{cam} frame {index} more than a frame early holds"
            );
            assert_eq!(
                clock_decision(target, (target + frame as i64 + 1) as u64, frame),
                ClockDecision::Drop,
                "{cam} frame {index} more than a frame late drops"
            );
        }
    }

    #[test]
    fn a_backward_master_jump_re_anchors_but_jitter_does_not() {
        let rate = 48_000;
        // 30 fps at 48 kHz.
        let frame = 1_600;

        // Forward movement is never a backward seek.
        assert_eq!(backward_seek(10_000, 12_000, rate, frame), None);
        // A few frames behind is jitter, not a seek.
        assert_eq!(backward_seek(10_000, 9_900, rate, frame), None);
        // The threshold is max(2 frames, rate / 4) = 12,000 samples (250 ms).
        // Exactly the threshold still holds; one sample more is a jump.
        assert_eq!(backward_seek(13_000, 1_000, rate, frame), None);
        assert_eq!(
            backward_seek(13_001, 1_000, rate, frame),
            Some(samples_to_pts_ns(1_000, rate))
        );
        // A song-length jump re-anchors at the new master position.
        assert_eq!(
            backward_seek(1_000_000, 1_000, rate, frame),
            Some(samples_to_pts_ns(1_000, rate))
        );
    }

    #[test]
    fn the_master_advances_between_clock_updates() {
        let at = Instant::now();
        assert_eq!(estimated_master(48_000, at, 48_000, at), 48_000);
        assert_eq!(
            estimated_master(48_000, at, 48_000, at + Duration::from_millis(500)),
            72_000
        );
    }

    #[test]
    fn a_clock_command_sets_and_clears_the_master() {
        let mut engine = Engine::new();
        let set = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"clock","master_sample":123456,"rate":48000}"#,
        ));
        assert_eq!(set["ok"], 1, "clock reply: {set}");
        assert_eq!(set["clock"]["mode"], "master");

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["clock"]["mode"], "master");
        assert_eq!(status["clock"]["master_sample"], 123456);
        assert_eq!(status["clock"]["rate"], 48000);

        let cleared = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"clock"}"#,
        ));
        assert_eq!(cleared["ok"], 1);
        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["clock"]["mode"], "wall");
        assert_eq!(status["clock"]["master_sample"], Value::Null);
        assert_eq!(status["clock"]["rate"], 48000);
    }

    #[test]
    fn a_switch_without_a_plan_is_refused() {
        let mut engine = Engine::new();
        let value = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"switch","source":{"kind":"test"}}"#,
        ));
        assert_eq!(value["ok"], 0);
        assert!(value["error"].as_str().unwrap_or("").contains("plan first"));
    }

    #[test]
    fn a_switch_without_a_source_is_refused() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {"source": {"kind": "test", "width": 4, "height": 4, "frames": 1}}
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        let value = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"switch"}"#,
        ));
        assert_eq!(value["ok"], 0);
        assert!(value["error"].as_str().unwrap_or("").contains("source"));
    }

    #[test]
    fn a_switch_while_stopped_replaces_the_plan_source() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {"source": {"kind": "test", "width": 4, "height": 4, "frames": 1}}
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);

        let switch = json!({
            "cmd": "video",
            "action": "switch",
            "source": {"kind": "test", "width": 9, "height": 7, "fps": 10, "frames": 3}
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &switch));
        assert_eq!(replied["ok"], 1, "switch reply: {replied}");
        assert_eq!(replied["queued"], false, "nothing is running to queue for");

        match engine.source.as_ref() {
            Some(SourceSpec::Test {
                width,
                height,
                frames,
                ..
            }) => {
                assert_eq!(*width, 9);
                assert_eq!(*height, 7);
                assert_eq!(*frames, Some(3));
            }
            other => panic!("the plan source was not replaced: {other:?}"),
        }
    }

    #[test]
    fn a_failed_switch_build_keeps_the_program_running() {
        let dir = temp_dir("switchfail");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 60, "frames": 600},
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );

        let mut before = 0;
        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            before = status["frames"].as_u64().unwrap_or(0);
            if before >= 1 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(before >= 1, "the worker wrote {before} frame(s)");

        // A target that passes parsing but fails to build in the worker: a
        // publish id the hub has not bound. Queued directly, exactly as the
        // worker takes it, so the failure is deterministic and needs no
        // ffmpeg. (Oversized dimensions are refused at parse time instead;
        // see `oversized_source_dimensions_are_refused`.)
        {
            let mut inner = lock(&engine.shared);
            inner.switch_request = Some(SwitchRequest {
                source: SourceSpec::Publish {
                    id: "missing-cam".to_string(),
                    width: 4,
                    height: 4,
                    fps: FrameRate::hz(30),
                },
                transition: SwitchTransition::cut(),
                at_end: false,
            });
        }

        let deadline = Instant::now() + Duration::from_secs(3);
        let mut saw_error = false;
        let mut after = before;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            let error = status["last_error"].as_str().unwrap_or("");
            if error.contains("switching") {
                saw_error = true;
            }
            after = status["frames"].as_u64().unwrap_or(0);
            if saw_error && after > before {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(saw_error, "the failed build was recorded in last_error");
        assert!(after > before, "the program kept writing frames");
        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(
            status["running"], true,
            "the failed switch did not stop the run"
        );

        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_switch_reports_the_transition_in_status() {
        let dir = temp_dir("switchstatus");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 100_000},
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );

        let switch = json!({
            "cmd": "video",
            "action": "switch",
            "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 100_000},
            "transition": {"kind": "fade", "duration": 100_000}
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &switch));
        assert_eq!(replied["ok"], 1, "switch reply: {replied}");
        assert_eq!(replied["queued"], true);

        let deadline = Instant::now() + Duration::from_secs(3);
        let mut kind = None;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            if let Some(transition) = status["transition"].as_object() {
                kind = transition
                    .get("kind")
                    .and_then(Value::as_str)
                    .map(str::to_string);
                if kind.is_some() {
                    break;
                }
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(kind.as_deref(), Some("fade"), "status names the transition");

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["running"], true);
        assert!(status["program"].is_string(), "status names the program");

        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_overlay_command_sets_reports_and_clears_it() {
        let dir = temp_dir("overlaycmd");
        let path = dir.join("overlay.rgba");
        fs::write(&path, vec![255u8; 2 * 2 * 4]).expect("write the overlay");
        let mut engine = Engine::new();

        let set = json!({
            "cmd": "video",
            "action": "overlay",
            "path": path.to_string_lossy(),
            "width": 2,
            "height": 2,
            "x": 5,
            "y": -3,
            "opacity": 50,
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &set));
        assert_eq!(replied["ok"], 1, "overlay reply: {replied}");
        assert_eq!(replied["overlay"]["width"], 2);
        assert_eq!(replied["overlay"]["height"], 2);
        assert_eq!(replied["overlay"]["x"], 5);
        assert_eq!(replied["overlay"]["y"], -3);
        assert_eq!(replied["overlay"]["opacity"], 50);

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["overlay"]["width"], 2);
        assert_eq!(status["overlay"]["opacity"], 50);
        // The existing fields are still there.
        assert_eq!(status["ok"], 1);
        assert!(status.get("program").is_some());
        assert!(status.get("transition").is_some());

        let cleared = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"overlay"}"#,
        ));
        assert_eq!(cleared["ok"], 1, "clear reply: {cleared}");
        assert_eq!(cleared["overlay"], Value::Null);
        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["overlay"], Value::Null);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_bad_overlay_leaves_the_previous_one_intact() {
        let dir = temp_dir("overlaybad");
        let good = dir.join("good.rgba");
        fs::write(&good, vec![255u8; 2 * 2 * 4]).expect("write the good overlay");
        let short = dir.join("short.rgba");
        fs::write(&short, vec![0u8; 4]).expect("write the short overlay");
        let huge = dir.join("huge.rgba");
        let file = fs::File::create(&huge).expect("create the sparse overlay");
        file.set_len(crate::MAX_OVERLAY_BYTES + 1)
            .expect("size the sparse overlay");
        drop(file);

        let mut engine = Engine::new();
        let set = json!({
            "cmd": "video",
            "action": "overlay",
            "path": good.to_string_lossy(),
            "width": 2,
            "height": 2,
            "opacity": 80,
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &set))["ok"], 1);

        for (label, command) in [
            (
                "wrong length",
                json!({"cmd":"video","action":"overlay","path": short.to_string_lossy(),"width":2,"height":2}),
            ),
            (
                "zero width",
                json!({"cmd":"video","action":"overlay","path": good.to_string_lossy(),"width":0,"height":2}),
            ),
            (
                "side too large",
                json!({"cmd":"video","action":"overlay","path": good.to_string_lossy(),"width":8193,"height":1}),
            ),
            (
                "file too large",
                json!({"cmd":"video","action":"overlay","path": huge.to_string_lossy(),"width":4096,"height":4096}),
            ),
        ] {
            let replied = reply(&handle_line(&mut engine, &command.to_string()));
            assert_eq!(replied["ok"], 0, "{label}: {replied}");
            assert!(
                replied["error"].as_str().unwrap_or("").contains("overlay"),
                "{label} names the stage: {replied}"
            );
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            assert_eq!(status["overlay"]["width"], 2, "{label} kept the overlay");
            assert_eq!(status["overlay"]["height"], 2, "{label} kept the overlay");
            assert_eq!(status["overlay"]["opacity"], 80, "{label} kept the overlay");
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_worker_composites_the_overlay_on_the_timeline_output() {
        let dir = temp_dir("overlayworker");
        let path = dir.join("overlay.rgba");
        // One opaque red pixel placed at (1, 1).
        fs::write(&path, [255u8, 0, 0, 255]).expect("write the overlay");

        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "fps": 30, "frames": 10000},
                "inserts": [{"name": "brightness", "controls": {"level": -255}}],
                "timeline": {"ops": [{"name": "freeze", "controls": {"frames": 2}}]},
                "sinks": [{"kind": "preview"}]
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");

        let set = json!({
            "cmd": "video",
            "action": "overlay",
            "path": path.to_string_lossy(),
            "width": 1,
            "height": 1,
            "x": 1,
            "y": 1,
            "opacity": 100,
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &set))["ok"], 1);
        let started = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"start"}"#,
        ));
        assert_eq!(started["ok"], 1, "start reply: {started}");

        let deadline = Instant::now() + Duration::from_secs(3);
        let mut port = None;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            port = status["sinks"][0]["port"].as_u64().map(|port| port as u16);
            if port.is_some() {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        let port = port.expect("the preview sink published its port");
        let mut stream =
            TcpStream::connect((Ipv4Addr::LOCALHOST, port)).expect("connect to the preview sink");
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .expect("set a read timeout");

        let mut saw_composite = false;
        let deadline = Instant::now() + Duration::from_secs(3);
        while Instant::now() < deadline {
            let mut header = [0u8; PREVIEW_HEADER_LEN];
            if stream.read_exact(&mut header).is_err() {
                break;
            }
            let header = PreviewHeader::from_bytes(&header).expect("a preview header");
            let Some(len) = header.frame_len() else {
                break;
            };
            let mut data = vec![0u8; len];
            if stream.read_exact(&mut data).is_err() {
                break;
            }
            let stride = header.stride as usize;
            let at = |x: usize, y: usize| y * stride + x * 4;
            if data[at(1, 1)..at(1, 1) + 4] == [255, 0, 0, 255] {
                // The overlay is on top of a frame the timeline produced; a
                // pixel outside it still carries the (brightness-blackened)
                // source colour.
                assert_eq!(data[at(0, 0)..at(0, 0) + 4], [0, 0, 0, 255]);
                saw_composite = true;
                break;
            }
        }
        assert!(saw_composite, "no preview frame carried the overlay");

        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_broadcast_plan_defaults_to_todays_profile_and_accepts_tiers() {
        let default = json!({"sinks": [{"kind": "broadcast", "port": 0}]});
        let specs = parse_sinks(default.as_object().expect("an object")).expect("default");
        match &specs[0] {
            SinkSpec::Broadcast { profile, .. } => {
                assert_eq!(*profile, BroadcastProfile::default())
            }
            other => panic!("expected a broadcast, got {other:?}"),
        }

        let tiers = [
            ("high", 5u32, 720u32),
            ("medium", 10, 720),
            ("low", 12, 480),
            ("lowest", 15, 360),
        ];
        for (name, q, height) in tiers {
            let plan = json!({"sinks": [{"kind": "broadcast", "profile": name}]});
            let specs = parse_sinks(plan.as_object().expect("an object")).expect("a named tier");
            match &specs[0] {
                SinkSpec::Broadcast { profile, .. } => {
                    assert_eq!(profile.q, q, "{name} q");
                    assert_eq!(profile.height, height, "{name} height");
                }
                other => panic!("expected a broadcast, got {other:?}"),
            }
        }

        // Explicit numbers override the named tier; `q` is the command spelling.
        let mixed = json!({"sinks": [{"kind": "broadcast", "profile": "low", "quality": 8}]});
        let specs = parse_sinks(mixed.as_object().expect("an object")).expect("mixed");
        match &specs[0] {
            SinkSpec::Broadcast { profile, .. } => {
                assert_eq!(profile.q, 8);
                assert_eq!(profile.height, 480);
            }
            other => panic!("expected a broadcast, got {other:?}"),
        }
    }

    #[test]
    fn an_unknown_or_invalid_broadcast_profile_is_refused() {
        for sink in [
            json!({"kind": "broadcast", "profile": "ultra"}),
            json!({"kind": "broadcast", "quality": 0}),
            json!({"kind": "broadcast", "height": 481}),
        ] {
            let plan = json!({ "sinks": [sink] });
            assert!(
                parse_sinks(plan.as_object().expect("an object")).is_err(),
                "a bad profile is refused: {sink}"
            );
        }
    }

    #[test]
    fn status_reports_the_broadcast_profile_and_the_command_changes_it() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 1},
                "sinks": [{"kind": "broadcast", "port": 0, "profile": "medium"}]
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "plan reply: {planned}");

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["sinks"][0]["name"], "broadcast");
        assert_eq!(status["sinks"][0]["profile"]["name"], "medium");
        assert_eq!(status["sinks"][0]["profile"]["q"], 10);
        assert_eq!(status["sinks"][0]["profile"]["height"], 720);

        let changed = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"broadcast_quality","q":12,"height":480}"#,
        ));
        assert_eq!(changed["ok"], 1, "command reply: {changed}");
        assert_eq!(changed["broadcast"]["name"], "low");
        assert_eq!(changed["broadcast"]["q"], 12);
        assert_eq!(changed["broadcast"]["height"], 480);

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["sinks"][0]["profile"]["name"], "low");
    }

    #[test]
    fn a_broadcast_quality_command_needs_a_broadcast_sink() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 1},
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        let refused = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"broadcast_quality","q":10,"height":720}"#,
        ));
        assert_eq!(refused["ok"], 0);
        assert!(refused["error"]
            .as_str()
            .unwrap_or_default()
            .contains("no broadcast sink"));
    }

    #[test]
    fn a_plan_with_preview_and_broadcast_reports_both() {
        let plan = json!({
            "sinks": [
                {"kind": "preview", "port": 0},
                {"kind": "broadcast", "port": 0}
            ]
        });
        let specs = parse_sinks(plan.as_object().expect("an object")).expect("parse the sinks");
        assert_eq!(specs.len(), 2);
        match &specs[0] {
            SinkSpec::Preview { port } => assert_eq!(*port, 0),
            other => panic!("expected a preview, got {other:?}"),
        }
        match &specs[1] {
            SinkSpec::Broadcast { port, format, .. } => {
                assert_eq!(*port, 0);
                assert_eq!(*format, BroadcastFormat::Jvid);
            }
            other => panic!("expected a broadcast, got {other:?}"),
        }

        let asked = sink_specs_json(&specs);
        assert_eq!(asked[0]["kind"], "preview");
        assert_eq!(asked[1]["kind"], "broadcast");
        assert_eq!(asked[1]["port"], 0);
        assert_eq!(asked[1]["format"], "jvid");

        let status = sink_specs_to_status(&specs);
        assert_eq!(status[0].name, "preview");
        assert_eq!(status[0].format, None);
        assert_eq!(status[1].name, "broadcast");
        assert_eq!(status[1].format.as_deref(), Some("jvid"));
    }

    #[test]
    fn parse_sinks_accepts_broadcast_and_rejects_an_unknown_kind() {
        let plan = json!({"sinks": [{"kind": "broadcast", "port": 0}]});
        let specs = parse_sinks(plan.as_object().expect("an object"))
            .expect("a broadcast sink is accepted");
        assert_eq!(specs.len(), 1);
        match &specs[0] {
            SinkSpec::Broadcast { port, format, .. } => {
                assert_eq!(*port, 0);
                assert_eq!(*format, BroadcastFormat::Jvid);
            }
            other => panic!("expected a broadcast, got {other:?}"),
        }
        let unknown = json!({"sinks": [{"kind": "teleport"}]});
        let error = parse_sinks(unknown.as_object().expect("an object"))
            .expect_err("an unknown sink kind is refused");
        assert!(error.contains("preview"), "{error}");
        assert!(error.contains("png"), "{error}");
        assert!(error.contains("broadcast"), "{error}");
    }

    #[test]
    fn parse_sinks_accepts_mjpeg_and_rejects_an_unknown_broadcast_format() {
        let plan = json!({"sinks": [{"kind": "broadcast", "port": 0, "format": "mjpeg"}]});
        let specs = parse_sinks(plan.as_object().expect("an object"))
            .expect("an mjpeg broadcast is accepted");
        match &specs[0] {
            SinkSpec::Broadcast { port, format, .. } => {
                assert_eq!(*port, 0);
                assert_eq!(*format, BroadcastFormat::Mjpeg);
            }
            other => panic!("expected a broadcast, got {other:?}"),
        }
        assert_eq!(sink_specs_json(&specs)[0]["format"], "mjpeg");

        let status = sink_specs_to_status(&specs);
        assert_eq!(status[0].format.as_deref(), Some("mjpeg"));

        let preview = sink_specs_to_status(&[SinkSpec::Preview { port: 0 }]);
        assert_eq!(preview[0].format, None, "a preview has no wire format");

        let unknown = json!({"sinks": [{"kind": "broadcast", "port": 0, "format": "mpeg"}]});
        let error = parse_sinks(unknown.as_object().expect("an object"))
            .expect_err("an unknown format is refused");
        assert_eq!(
            error,
            "unknown broadcast format \"mpeg\"; expected \"jvid\" or \"mjpeg\""
        );
    }

    /// A program shape for the sinks that need one.
    fn test_info(width: u32, height: u32) -> SourceInfo {
        SourceInfo {
            format: PixelFormat::Rgba8,
            width,
            height,
            fps: FrameRate::hz(30),
            frame_count: None,
        }
    }

    #[test]
    fn parse_sinks_accepts_stream_and_rejects_an_unknown_format() {
        let plan = json!({"sinks": [{"kind": "stream", "port": 0, "format": "fmp4"}]});
        let specs = parse_sinks(plan.as_object().expect("an object")).expect("a stream sink");
        match &specs[0] {
            SinkSpec::Stream { port, format, .. } => {
                assert_eq!(*port, 0);
                assert_eq!(*format, StreamFormat::Fmp4);
            }
            other => panic!("expected a stream, got {other:?}"),
        }
        assert_eq!(sink_specs_json(&specs)[0]["kind"], "stream");
        assert_eq!(sink_specs_json(&specs)[0]["format"], "fmp4");
        let status = sink_specs_to_status(&specs);
        assert_eq!(status[0].name, "stream");
        assert_eq!(status[0].format.as_deref(), Some("fmp4"));

        // The format may be omitted and defaults to fmp4.
        let defaulted = json!({"sinks": [{"kind": "stream"}]});
        let specs = parse_sinks(defaulted.as_object().expect("an object"))
            .expect("a stream sink without a format");
        match &specs[0] {
            SinkSpec::Stream { format, .. } => assert_eq!(*format, StreamFormat::Fmp4),
            other => panic!("expected a stream, got {other:?}"),
        }

        let webm = json!({"sinks": [{"kind": "stream", "format": "webm"}]});
        let specs = parse_sinks(webm.as_object().expect("an object")).expect("webm is accepted");
        assert_eq!(sink_specs_json(&specs)[0]["format"], "webm");

        let unknown = json!({"sinks": [{"kind": "stream", "format": "mkv"}]});
        let error = parse_sinks(unknown.as_object().expect("an object"))
            .expect_err("an unknown stream format is refused");
        assert_eq!(
            error,
            "unknown stream format \"mkv\"; expected \"fmp4\" or \"webm\""
        );
    }

    #[test]
    fn build_sinks_binds_a_stream_and_reports_its_port() {
        let (mut sinks, status) = build_sinks(
            &[SinkSpec::Stream {
                port: 0,
                format: StreamFormat::Fmp4,
                audio_filter: None,
            }],
            &test_info(64, 48),
            None,
            (64, 48),
            None,
        )
        .expect("bind the stream sink");
        assert_eq!(sinks.len(), 1);
        assert_eq!(sinks[0].name(), "stream");
        assert_eq!(status[0].name, "stream");
        assert_eq!(status[0].format.as_deref(), Some("fmp4"));
        let port = status[0].port.expect("the stream reports its bound port");
        assert!(port > 0, "port 0 is answered with a real port");
        sinks[0].finish().expect("finish");
    }

    #[test]
    fn a_4k_plan_lifts_the_stream_ceiling_and_an_uncapped_plan_keeps_1080() {
        // A plan cap of 2160 is the stream ceiling, so a 4K source is bound at
        // its intended output instead of being scaled back to 1080.
        assert_eq!(stream_ceiling(Some(2160)), 2160);
        assert_eq!(
            capped_dimensions(3840, 2160, 2160),
            (3840, 2160),
            "the plan's source is already capped to the ceiling"
        );
        let (mut sinks, status) = build_sinks(
            &[SinkSpec::Stream {
                port: 0,
                format: StreamFormat::Fmp4,
                audio_filter: None,
            }],
            &test_info(3840, 2160),
            None,
            (3840, 2160),
            Some(2160),
        )
        .expect("bind a 4K stream");
        assert_eq!(status[0].name, "stream");
        assert!(status[0].port.expect("the bound port") > 0);
        sinks[0].finish().expect("finish");

        // No plan cap (Studio, Test, Gst) keeps the historical 1080 ceiling.
        assert_eq!(DEFAULT_STREAM_MAX_HEIGHT, 1080);
        assert_eq!(stream_ceiling(None), 1080);
        let (mut sinks, _) = build_sinks(
            &[SinkSpec::Stream {
                port: 0,
                format: StreamFormat::Fmp4,
                audio_filter: None,
            }],
            &test_info(640, 360),
            None,
            (640, 360),
            None,
        )
        .expect("bind a stream with no plan cap");
        sinks[0].finish().expect("finish");
    }

    #[test]
    fn a_seek_before_start_is_stored_and_publishes_the_clock() {
        let mut engine = Engine::new();
        let seek = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"seek","master_sample":96000,"rate":48000}"#,
        ));
        assert_eq!(seek["ok"], 1, "seek reply: {seek}");
        assert_eq!(seek["seek"]["master_sample"], 96000);
        assert_eq!(seek["seek"]["rate"], 48000);
        {
            let inner = lock(&engine.shared);
            assert_eq!(inner.master_sample, Some(96000));
            assert_eq!(inner.rate, 48000);
            let request = inner
                .seek_request
                .expect("the seek is queued for the worker");
            assert_eq!(request.master_sample, 96000);
            assert_eq!(request.rate, 48000);
        }

        // The rate defaults to 48 kHz.
        let defaulted = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"seek","master_sample":0}"#,
        ));
        assert_eq!(defaulted["ok"], 1, "defaulted reply: {defaulted}");
        assert_eq!(defaulted["seek"]["rate"], 48000);

        // Missing, negative and zero-rate values are refused.
        for bad in [
            r#"{"cmd":"video","action":"seek"}"#,
            r#"{"cmd":"video","action":"seek","master_sample":-1}"#,
            r#"{"cmd":"video","action":"seek","master_sample":1,"rate":0}"#,
        ] {
            let refused = reply(&handle_line(&mut engine, bad));
            assert_eq!(refused["ok"], 0, "{bad}: {refused}");
        }
    }

    #[test]
    fn a_seek_before_start_is_applied_before_the_first_frame() {
        let dir = temp_dir("seek-worker");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 300},
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);

        let seek = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"seek","master_sample":96000,"rate":48000}"#,
        ));
        assert_eq!(seek["ok"], 1);
        let started = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"start"}"#,
        ));
        assert_eq!(started["ok"], 1, "start reply: {started}");

        // The worker takes the request at the top of its first loop, before it
        // asks the source for a frame, so it is gone by the time frames arrive.
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut applied = false;
        while Instant::now() < deadline {
            {
                let inner = lock(&engine.shared);
                if inner.seek_request.is_none() && inner.frames >= 1 {
                    applied = true;
                    break;
                }
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(applied, "the worker applied the queued seek before a frame");

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["clock"]["mode"], "master");
        assert_eq!(status["clock"]["master_sample"], 96000);

        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1);

        // A seek sent while stopped is stored for the next start too.
        let again = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"seek","master_sample":48000}"#,
        ));
        assert_eq!(again["ok"], 1);
        assert!(lock(&engine.shared).seek_request.is_some());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn record_started_while_paused_seeds_the_held_frame() {
        if std::process::Command::new("ffmpeg")
            .arg("-version")
            .output()
            .is_err()
        {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let dir = temp_dir("record-seed");
        let path = dir.join("seed.webm");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 320, "height": 180, "fps": 15, "frames": 300}
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );

        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            if video_status(&mut engine)["frames"].as_u64().unwrap_or(0) > 0 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }

        let paused = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"pause"}"#,
        ));
        assert_eq!(paused["paused"], true);
        thread::sleep(Duration::from_millis(120));

        let record = json!({
            "cmd": "video",
            "action": "record",
            "on": true,
            "path": path.to_string_lossy(),
            "crf": 30
        })
        .to_string();
        let started = reply(&handle_line(&mut engine, &record));
        assert_eq!(started["ok"], 1, "record reply: {started}");

        // The held frame is written without a resume.
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut seeded = 0;
        while Instant::now() < deadline {
            seeded = video_status(&mut engine)["recording"]["frames"]
                .as_u64()
                .unwrap_or(0);
            if seeded >= 1 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(
            seeded >= 1,
            "the paused frame was not seeded into the recorder"
        );

        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"resume"}"#
            ))["ok"],
            1
        );
        thread::sleep(Duration::from_millis(350));
        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"record","on":false}"#,
        ));
        assert_eq!(stopped["ok"], 1);
        assert!(
            stopped["recording"]["frames"].as_u64().unwrap_or(0) > 1,
            "the recorder did not continue after resume"
        );
        let size = fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        assert!(size > 0, "the recording file is empty");
        let _ = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"stop"}"#,
        ));
        let _ = fs::remove_dir_all(&dir);
    }

    /// Read the current status through the same parser the socket uses.
    fn video_status(engine: &mut Engine) -> Value {
        reply(&handle_line(engine, r#"{"cmd":"video","action":"status"}"#))
    }

    #[test]
    fn pause_stops_frames_and_resume_continues() {
        let dir = temp_dir("pause-resume");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 300},
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut frames = 0;
        while Instant::now() < deadline {
            frames = video_status(&mut engine)["frames"].as_u64().unwrap_or(0);
            if frames > 0 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(frames > 0, "the worker never wrote a frame");

        let paused = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"pause"}"#,
        ));
        assert_eq!(paused["ok"], 1, "pause reply: {paused}");
        assert_eq!(paused["paused"], true);

        // Let the worker reach its idle check, then confirm the count is still.
        thread::sleep(Duration::from_millis(120));
        let baseline = video_status(&mut engine)["frames"].as_u64().unwrap_or(0);
        thread::sleep(Duration::from_millis(150));
        let held = video_status(&mut engine);
        assert_eq!(
            held["frames"].as_u64().unwrap_or(0),
            baseline,
            "a paused worker wrote another frame"
        );
        assert_eq!(held["paused"], true);

        let resumed = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"resume"}"#,
        ));
        assert_eq!(resumed["ok"], 1, "resume reply: {resumed}");
        assert_eq!(resumed["paused"], false);

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut advanced = baseline;
        while Instant::now() < deadline {
            advanced = video_status(&mut engine)["frames"].as_u64().unwrap_or(0);
            if advanced > baseline {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(
            advanced > baseline,
            "resume did not advance frames: {advanced} vs {baseline}"
        );
        assert_eq!(video_status(&mut engine)["paused"], false);

        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"stop"}"#
            ))["ok"],
            1
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn pause_before_start_is_accepted_and_start_clears_it() {
        let mut engine = Engine::new();
        // Pause is accepted and idempotent before a run exists.
        for _ in 0..2 {
            let paused = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"pause"}"#,
            ));
            assert_eq!(paused["ok"], 1, "pause reply: {paused}");
            assert_eq!(paused["paused"], true);
        }
        let status = video_status(&mut engine);
        assert_eq!(status["running"], false);
        assert_eq!(
            status["paused"], false,
            "paused only reports true while a run is alive"
        );

        let dir = temp_dir("pause-before-start");
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 300},
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);

        let started = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"start"}"#,
        ));
        assert_eq!(started["ok"], 1, "start reply: {started}");

        // Start clears the stored pause, so the run actually presents frames.
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut frames = 0;
        while Instant::now() < deadline {
            frames = video_status(&mut engine)["frames"].as_u64().unwrap_or(0);
            if frames > 0 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(frames > 0, "a pause before start stopped the run");
        assert_eq!(video_status(&mut engine)["paused"], false);

        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"stop"}"#
            ))["ok"],
            1
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_seek_while_paused_presents_one_frame_and_stays_paused() {
        let dir = temp_dir("pause-seek");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 8, "height": 4, "fps": 30, "frames": 300},
                "sinks": [{"kind": "png", "dir": dir.to_string_lossy(), "prefix": "frame"}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut frames = 0;
        while Instant::now() < deadline {
            frames = video_status(&mut engine)["frames"].as_u64().unwrap_or(0);
            if frames > 0 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(frames > 0, "the worker never wrote a frame");

        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"pause"}"#
            ))["ok"],
            1
        );
        // Let the pause take effect before the seek arrives.
        thread::sleep(Duration::from_millis(120));
        let baseline = video_status(&mut engine)["frames"].as_u64().unwrap_or(0);

        let seek = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"seek","master_sample":48000,"rate":48000}"#,
        ));
        assert_eq!(seek["ok"], 1, "seek reply: {seek}");

        // The worker presents exactly one frame at the new position.
        let deadline = Instant::now() + Duration::from_secs(2);
        let mut presented = baseline;
        while Instant::now() < deadline {
            presented = video_status(&mut engine)["frames"].as_u64().unwrap_or(0);
            if presented > baseline {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(
            presented,
            baseline + 1,
            "a paused seek must present exactly one frame"
        );

        // And it stays paused rather than resuming the whole timeline.
        thread::sleep(Duration::from_millis(150));
        let after = video_status(&mut engine);
        assert_eq!(
            after["frames"].as_u64().unwrap_or(0),
            baseline + 1,
            "the worker kept presenting after the paused seek"
        );
        assert_eq!(after["paused"], true);

        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"stop"}"#
            ))["ok"],
            1
        );
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn build_sinks_binds_a_broadcast_and_reports_its_port() {
        let (mut sinks, status) = build_sinks(
            &[SinkSpec::Broadcast {
                port: 0,
                format: BroadcastFormat::Jvid,
                profile: BroadcastProfile::default(),
            }],
            &test_info(64, 48),
            None,
            (64, 48),
            None,
        )
        .expect("bind the broadcast sink");
        assert_eq!(sinks.len(), 1);
        assert_eq!(sinks[0].name(), "broadcast");
        assert_eq!(status[0].name, "broadcast");
        assert_eq!(status[0].format.as_deref(), Some("jvid"));
        assert_eq!(status[0].profile, Some(BroadcastProfile::default()));
        let port = status[0]
            .port
            .expect("the broadcast reports its bound port");
        assert!(port > 0, "port 0 is answered with a real port");
        sinks[0].finish().expect("finish");
    }

    #[test]
    fn sink_dimensions_follow_a_size_changing_geometry() {
        let info = test_info(64, 48);
        // No geometry, or one that keeps the shape: the source's own size.
        assert_eq!(sink_dimensions(None, &info), (64, 48));
        let mut half = GeometryPlan::new();
        half.push(GeometryOp::Rotate { turns: 2 });
        assert_eq!(sink_dimensions(Some(&half), &info), (64, 48));

        // A scale binds at the scaled size.
        let mut scale = GeometryPlan::new();
        scale.push(GeometryOp::Scale {
            width: 32,
            height: 32,
            mode: ScaleMode::Stretch,
        });
        assert_eq!(sink_dimensions(Some(&scale), &info), (32, 32));

        // A quarter turn swaps width and height.
        let mut rotate = GeometryPlan::new();
        rotate.push(GeometryOp::Rotate { turns: 1 });
        assert_eq!(sink_dimensions(Some(&rotate), &info), (48, 64));
    }

    #[test]
    fn a_bad_clock_value_is_refused() {
        let mut engine = Engine::new();
        let negative = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"clock","master_sample":-1}"#,
        ));
        assert_eq!(negative["ok"], 0, "negative: {negative}");
        assert!(negative["error"]
            .as_str()
            .unwrap_or("")
            .contains("master_sample"));

        let fractional = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"clock","master_sample":1.5}"#,
        ));
        assert_eq!(fractional["ok"], 0, "fractional: {fractional}");

        let zero_rate = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"clock","master_sample":0,"rate":0}"#,
        ));
        assert_eq!(zero_rate["ok"], 0, "zero rate: {zero_rate}");
    }

    fn ffmpeg_available() -> bool {
        std::process::Command::new("ffmpeg")
            .arg("-version")
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status()
            .map(|status| status.success())
            .unwrap_or(false)
    }

    #[test]
    fn a_record_request_is_armed_until_a_start_and_cleared_by_stop() {
        let dir = temp_dir("record-arm");
        let path = dir.join("armed.webm");
        let mut engine = Engine::new();
        let armed = reply(&handle_line(
            &mut engine,
            &json!({
                "cmd": "video",
                "action": "record",
                "on": true,
                "path": path.to_string_lossy(),
                "crf": 28,
            })
            .to_string(),
        ));
        assert_eq!(armed["ok"], 1, "arm reply: {armed}");
        assert_eq!(armed["armed"], true);
        assert_eq!(armed["queued"], false);
        assert_eq!(armed["crf"], 28);

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["recording"]["armed"], true);
        assert_eq!(status["recording"]["on"], false);
        assert_eq!(
            status["recording"]["path"].as_str(),
            Some(path.to_string_lossy().as_ref())
        );

        let off = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"record","on":false}"#,
        ));
        assert_eq!(off["ok"], 1, "off reply: {off}");
        assert_eq!(off["recording"]["armed"], false);
        assert_eq!(off["recording"]["on"], false);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_record_request_refuses_a_bad_path_or_crf_and_allows_an_empty_file() {
        let dir = temp_dir("record-parse");
        let mut engine = Engine::new();

        let relative = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"record","on":true,"path":"out.webm"}"#,
        ));
        assert_eq!(relative["ok"], 0, "relative: {relative}");

        let unsupported = reply(&handle_line(
            &mut engine,
            &json!({
                "cmd": "video",
                "action": "record",
                "on": true,
                "path": dir.join("out.mkv").to_string_lossy(),
            })
            .to_string(),
        ));
        assert_eq!(unsupported["ok"], 0, "extension: {unsupported}");
        assert!(unsupported["error"]
            .as_str()
            .unwrap_or("")
            .contains("extension"));

        let used = dir.join("used.webm");
        fs::write(&used, b"not ours").expect("write the used file");
        let refused = reply(&handle_line(
            &mut engine,
            &json!({
                "cmd": "video",
                "action": "record",
                "on": true,
                "path": used.to_string_lossy(),
            })
            .to_string(),
        ));
        assert_eq!(refused["ok"], 0, "used file: {refused}");
        assert!(refused["error"]
            .as_str()
            .unwrap_or("")
            .contains("not empty"));

        let bad_crf = reply(&handle_line(
            &mut engine,
            &json!({
                "cmd": "video",
                "action": "record",
                "on": true,
                "path": dir.join("crf.webm").to_string_lossy(),
                "crf": 52,
            })
            .to_string(),
        ));
        assert_eq!(bad_crf["ok"], 0, "crf: {bad_crf}");

        // The manager reserves the name with O_EXCL, so a zero-byte file is
        // ours to fill.
        let reserved = dir.join("reserved.webm");
        fs::write(&reserved, b"").expect("reserve the name");
        let allowed = reply(&handle_line(
            &mut engine,
            &json!({
                "cmd": "video",
                "action": "record",
                "on": true,
                "path": reserved.to_string_lossy(),
            })
            .to_string(),
        ));
        assert_eq!(allowed["ok"], 1, "empty file: {allowed}");
        assert_eq!(allowed["armed"], true);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_armed_recording_starts_with_the_run_and_writes_a_file() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let dir = temp_dir("record-armed-run");
        let path = dir.join("armed-run.webm");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 32, "height": 24, "fps": 30, "frames": 600},
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        let armed = reply(&handle_line(
            &mut engine,
            &json!({
                "cmd": "video",
                "action": "record",
                "on": true,
                "path": path.to_string_lossy(),
            })
            .to_string(),
        ));
        assert_eq!(armed["armed"], true, "arm reply: {armed}");

        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut recorded = 0;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            if status["recording"]["on"] == true {
                recorded = status["recording"]["frames"].as_u64().unwrap_or(0);
                if recorded >= 2 {
                    break;
                }
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(recorded >= 2, "the recorder wrote {recorded} frame(s)");

        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"stop"}"#
            ))["ok"],
            1
        );
        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(status["recording"]["on"], false);
        assert!(status["recording"]["error"].is_null());
        let metadata = fs::metadata(&path).expect("the recording exists");
        assert!(metadata.len() > 0, "the recording is not empty");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_live_record_command_starts_and_finalizes_a_webm() {
        if !ffmpeg_available() {
            eprintln!("skipping: ffmpeg is not installed");
            return;
        }
        let dir = temp_dir("record-live");
        let path = dir.join("live.webm");
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 32, "height": 24, "fps": 30, "frames": 600},
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"start"}"#
            ))["ok"],
            1
        );

        let queued = reply(&handle_line(
            &mut engine,
            &json!({
                "cmd": "video",
                "action": "record",
                "on": true,
                "path": path.to_string_lossy(),
                "crf": 34,
            })
            .to_string(),
        ));
        assert_eq!(queued["ok"], 1, "record reply: {queued}");
        assert_eq!(queued["queued"], true);
        assert_eq!(queued["armed"], false);

        let deadline = Instant::now() + Duration::from_secs(5);
        let mut recorded = 0;
        while Instant::now() < deadline {
            let status = reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"status"}"#,
            ));
            recorded = status["recording"]["frames"].as_u64().unwrap_or(0);
            if recorded >= 2 {
                break;
            }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(recorded >= 2, "the recorder wrote {recorded} frame(s)");

        let off = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"record","on":false}"#,
        ));
        assert_eq!(off["ok"], 1, "off reply: {off}");
        assert_eq!(off["recording"]["on"], false);
        assert!(off["recording"]["frames"].as_u64().unwrap_or(0) >= 2);
        assert!(off["recording"]["error"].is_null());

        assert_eq!(
            reply(&handle_line(
                &mut engine,
                r#"{"cmd":"video","action":"stop"}"#
            ))["ok"],
            1
        );
        let metadata = fs::metadata(&path).expect("the recording exists");
        assert!(metadata.len() > 0, "the recording is not empty");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn base64_encodes_rfc4648_vectors() {
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"f"), "Zg==");
        assert_eq!(base64_encode(b"fo"), "Zm8=");
        assert_eq!(base64_encode(b"foo"), "Zm9v");
        assert_eq!(base64_encode(b"foobar"), "Zm9vYmFy");
    }

    #[test]
    fn vision_commands_answer_and_refuse_a_non_camera_source() {
        let mut engine = Engine::new();
        let idle = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"vision_status"}"#,
        ));
        assert_eq!(idle["ok"], 1, "{idle}");
        assert_eq!(idle["vision"]["running"], false);
        let marked = vision_status_json(Some(&crate::VisionStatus {
            running: true,
            device: std::path::PathBuf::from("/dev/video0"),
            width: 640,
            height: 480,
            fps: crate::source::FrameRate::hz(10),
            frames: 0,
            motion_frames: 0,
            motion: false,
            hand_hold: false,
            error: None,
            model_dir: None,
            tflite: true,
            hands: 0,
            gesture: None,
            gesture_score: 0.0,
            hand_landmarks: Vec::new(),
            hand_sample: 4,
            models: true,
            model_error: None,
            face: false,
            face_presence: 0.0,
            face_features: None,
            face_gaze: None,
            face_sample: 9,
            face_models: true,
            face_error: None,
        }));
        assert_eq!(marked["hand_sample"], 4);
        assert_eq!(marked["face_sample"], 9);
        assert_eq!(marked["hand_hold"], false);

        let held = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"vision_hold","ms":1000}"#,
        ));
        assert_eq!(held["ok"], 0, "a stopped worker has no hand pass to hold: {held}");
        assert!(
            held["error"].as_str().unwrap_or("").contains("vision camera"),
            "the refusal names the vision camera: {held}"
        );

        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"vision_stop"}"#,
        ));
        assert_eq!(stopped["ok"], 1, "{stopped}");
        assert_eq!(stopped["vision"]["running"], false);

        let no_frame = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"vision_frame"}"#,
        ));
        assert_eq!(no_frame["ok"], 0, "{no_frame}");
        assert!(
            no_frame["error"].as_str().unwrap_or("").contains("vision camera"),
            "a stopped worker has no frame to lend: {no_frame}"
        );

        let refused = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"vision_start","source":{"kind":"test"}}"#,
        ));
        assert_eq!(refused["ok"], 0, "{refused}");
        assert!(
            refused["error"].as_str().unwrap_or("").contains("camera"),
            "the refusal names the camera rule: {refused}"
        );

        let bad_path = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"vision_start","source":{"kind":"camera","device":"/tmp/video0"}}"#,
        ));
        assert_eq!(bad_path["ok"], 0, "{bad_path}");
        assert!(
            bad_path["error"].as_str().unwrap_or("").contains("/dev/"),
            "the device rule is enforced: {bad_path}"
        );

        let relative_dir = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"vision_start","model_dir":"models","source":{"kind":"camera","device":"/dev/video0"}}"#,
        ));
        assert_eq!(relative_dir["ok"], 0, "{relative_dir}");
        assert!(
            relative_dir["error"].as_str().unwrap_or("").contains("absolute"),
            "a relative model directory is refused: {relative_dir}"
        );

        let missing_dir = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"vision_start","model_dir":"/nonexistent/vision-models","source":{"kind":"camera","device":"/dev/video0"}}"#,
        ));
        assert_eq!(missing_dir["ok"], 0, "{missing_dir}");
        assert!(
            missing_dir["error"].as_str().unwrap_or("").contains("model directory"),
            "a missing model directory is refused before the camera opens: {missing_dir}"
        );
    }

    #[test]
    fn camera_watch_commands_validate_and_list() {
        let mut engine = Engine::new();
        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"camera_watch_status"}"#,
        ));
        assert_eq!(status["ok"], 1, "{status}");
        assert_eq!(status["watches"].as_array().map(|a| a.len()), Some(0));

        let bad_id = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"camera_watch_start","id":"bad id!","source":{"kind":"camera","device":"/dev/video0"}}"#,
        ));
        assert_eq!(bad_id["ok"], 0, "{bad_id}");
        assert!(
            bad_id["error"].as_str().unwrap_or("").contains("id"),
            "a bad watch id is refused: {bad_id}"
        );

        let non_camera = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"camera_watch_start","id":"cam1","source":{"kind":"test"}}"#,
        ));
        assert_eq!(non_camera["ok"], 0, "{non_camera}");
        assert!(
            non_camera["error"].as_str().unwrap_or("").contains("camera"),
            "a non-camera source is refused: {non_camera}"
        );

        let bad_device = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"camera_watch_start","id":"cam1","source":{"kind":"camera","device":"/tmp/video0"}}"#,
        ));
        assert_eq!(bad_device["ok"], 0, "{bad_device}");
        assert!(
            bad_device["error"].as_str().unwrap_or("").contains("/dev/"),
            "the device rule is enforced: {bad_device}"
        );

        let stopped = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"camera_watch_stop","id":"cam1"}"#,
        ));
        assert_eq!(stopped["ok"], 1, "{stopped}");
        assert_eq!(stopped["stopped"], 0, "stopping an unknown watch is harmless");
        let no_id = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"camera_watch_stop"}"#,
        ));
        assert_eq!(no_id["ok"], 0, "{no_id}");

        let mjpeg_ok = camera_watch_config_from(
            &serde_json::json!({
                "source": {
                    "kind": "camera", "device": "/dev/video0", "format": "mjpeg"
                }
            })
            .as_object()
            .unwrap()
            .clone(),
        )
        .expect("an mjpeg watch config resolves");
        assert_eq!(mjpeg_ok.format, CameraWatchFormat::Mjpeg);
        let bad_format = camera_watch_config_from(
            &serde_json::json!({
                "source": {
                    "kind": "camera", "device": "/dev/video0", "format": "mpeg"
                }
            })
            .as_object()
            .unwrap()
            .clone(),
        );
        assert!(bad_format.is_err(), "an unknown watch format is refused");
    }

    #[test]
    fn a_camera_source_is_planned_and_can_be_enumerated() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {
                    "kind": "camera", "device": "/dev/video2",
                    "width": 640, "height": 480, "fps": 10
                },
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        let planned = reply(&handle_line(&mut engine, &plan));
        assert_eq!(planned["ok"], 1, "camera plan: {planned}");
        assert_eq!(planned["source"], "camera");
        match engine.source.as_ref() {
            Some(SourceSpec::Camera {
                device,
                width,
                height,
                fps,
            }) => {
                assert_eq!(device, Path::new("/dev/video2"));
                assert_eq!((*width, *height), (640, 480));
                assert_eq!(*fps, FrameRate::hz(10));
            }
            other => panic!("the program did not resolve to camera: {other:?}"),
        }

        let listed = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"cameras"}"#,
        ));
        assert_eq!(listed["ok"], 1, "camera list: {listed}");
        assert!(listed["cameras"].is_array(), "cameras is an array: {listed}");
        assert!(listed["active"].is_array(), "active captures are listed: {listed}");
    }

    #[test]
    fn a_camera_source_refuses_a_path_outside_dev() {
        let mut engine = Engine::new();
        for bad in ["relative", "/tmp/video0"] {
            let plan = json!({
                "cmd": "video",
                "action": "plan",
                "plan": {
                    "source": {"kind": "camera", "device": bad},
                    "sinks": [{"kind": "preview", "port": 0}]
                }
            })
            .to_string();
            let refused = reply(&handle_line(&mut engine, &plan));
            assert_eq!(refused["ok"], 0, "bad device {bad}: {refused}");
            assert!(
                refused["error"].as_str().unwrap_or("").contains("/dev/"),
                "the refusal names the /dev rule: {refused}"
            );
        }
    }

    #[test]
    fn a_plan_with_publish_sources_reports_ports_and_resolves_the_program() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "sources": {
                    "cam-a": {
                        "kind": "publish", "width": 4, "height": 3, "fps": 24,
                        "inserts": [{"name": "brightness", "controls": {"level": 10}}]
                    },
                    "cam-b": {"kind": "publish", "width": 4, "height": 3, "fps": 24}
                },
                "displayed": ["cam-a", "cam-b"],
                "source": {"kind": "publish", "id": "cam-a"},
                "sinks": [{"kind": "preview", "port": 0}]
            }
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &plan));
        assert_eq!(replied["ok"], 1, "{replied}");
        let ports = replied["publish_ports"]
            .as_object()
            .expect("a publish_ports object");
        assert_eq!(ports.len(), 2, "{replied}");
        for id in ["cam-a", "cam-b"] {
            assert!(
                ports.get(id).and_then(Value::as_u64).unwrap_or(0) > 0,
                "{id} has a bound port: {replied}"
            );
        }

        let catalog = engine.publish.catalog();
        let cam_a = catalog.get("cam-a").expect("cam-a is configured");
        assert_eq!(cam_a.plan.names(), vec!["brightness"]);
        match engine.source.as_ref() {
            Some(SourceSpec::Publish {
                id,
                width,
                height,
                fps,
            }) => {
                assert_eq!(id, "cam-a");
                assert_eq!((*width, *height), (4, 3));
                assert_eq!(*fps, FrameRate::hz(24));
            }
            other => panic!("the program did not resolve to cam-a: {other:?}"),
        }

        let status = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ));
        assert_eq!(
            status["publish_ports"].as_object().map(Map::len),
            Some(2),
            "status carries the same ports: {status}"
        );
    }

    #[test]
    fn a_switch_to_a_second_published_id_reuses_its_listener() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "sources": {
                    "cam-a": {"kind": "publish", "width": 4, "height": 3, "fps": 24},
                    "cam-b": {"kind": "publish", "width": 4, "height": 3, "fps": 24}
                },
                "source": {"kind": "publish", "id": "cam-a"}
            }
        })
        .to_string();
        assert_eq!(reply(&handle_line(&mut engine, &plan))["ok"], 1);
        let before = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ))["publish_ports"]
            .clone();

        let switch = json!({
            "cmd": "video",
            "action": "switch",
            "source": {"kind": "publish", "id": "cam-b"}
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &switch));
        assert_eq!(replied["ok"], 1, "{replied}");
        assert_eq!(replied["queued"], false, "nothing is running to queue for");
        assert_eq!(replied["source"], "publish");
        match engine.source.as_ref() {
            Some(SourceSpec::Publish { id, .. }) => assert_eq!(id, "cam-b"),
            other => panic!("the switch did not resolve cam-b: {other:?}"),
        }

        let after = reply(&handle_line(
            &mut engine,
            r#"{"cmd":"video","action":"status"}"#,
        ))["publish_ports"]
            .clone();
        assert_eq!(before, after, "a switch reuses the bound listener");
    }

    #[test]
    fn a_plan_naming_an_unbound_publish_id_is_refused() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {"source": {"kind": "publish", "id": "ghost"}}
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &plan));
        assert_eq!(replied["ok"], 0, "{replied}");
        assert!(
            replied["error"].as_str().unwrap_or("").contains("ghost"),
            "{replied}"
        );
    }

    #[test]
    fn a_plan_without_sources_keeps_an_empty_publish_map() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {"source": {"kind": "test", "width": 4, "height": 4, "frames": 1}}
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &plan));
        assert_eq!(replied["ok"], 1, "{replied}");
        assert_eq!(replied["publish_ports"], json!({}));
        assert_eq!(replied["mux_audio"], true);
    }

    #[test]
    fn a_plan_can_leave_the_audio_out_of_the_stream() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "frames": 1},
                "sinks": [{"kind": "stream", "port": 0, "format": "fmp4"}],
                "mux_audio": false
            }
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &plan));
        assert_eq!(replied["ok"], 1, "{replied}");
        assert_eq!(replied["mux_audio"], false);
        let status = reply(&handle_line(
            &mut engine,
            &json!({"cmd": "video", "action": "status"}).to_string(),
        ));
        assert_eq!(status["mux_audio"], false);
    }

    #[test]
    fn a_plan_reads_and_reports_its_readahead() {
        let mut engine = Engine::new();
        let plan = json!({
            "cmd": "video",
            "action": "plan",
            "plan": {
                "source": {"kind": "test", "width": 4, "height": 4, "frames": 1},
                "sinks": [{"kind": "stream", "port": 0, "format": "fmp4"}],
                "mux_audio": true,
                "readahead_ms": 4000
            }
        })
        .to_string();
        let replied = reply(&handle_line(&mut engine, &plan));
        assert_eq!(replied["ok"], 1, "{replied}");
        assert_eq!(replied["readahead_ms"], 4000);
        let status = reply(&handle_line(
            &mut engine,
            &json!({"cmd": "video", "action": "status"}).to_string(),
        ));
        assert_eq!(status["readahead_ms"], 4000);
        assert_eq!(
            parse_readahead_ms(
                &json!({"readahead_ms": 99_999})
                    .as_object()
                    .cloned()
                    .unwrap()
            ),
            Ok(MAX_READAHEAD_MS)
        );
        assert_eq!(parse_readahead_ms(&Map::new()), Ok(0));
        assert!(
            parse_readahead_ms(&json!({"readahead_ms": -1}).as_object().cloned().unwrap()).is_err()
        );
    }

    #[test]
    fn a_readahead_deadline_sits_in_the_past() {
        let now = Instant::now();
        assert_eq!(
            readahead_deadline(now, Duration::from_millis(4000)),
            now - Duration::from_millis(4000)
        );
        assert_eq!(readahead_deadline(now, Duration::ZERO), now);
    }

    fn direct_source() -> SourceSpec {
        SourceSpec::Ffmpeg {
            path: PathBuf::from("/videos/film.mp4"),
            width: 1280,
            height: 720,
            fps: FrameRate::hz(24),
            max_height: Some(720),
            max_fps: Some(24),
            scale: true,
        }
    }

    fn direct_sink() -> SinkSpec {
        SinkSpec::Stream {
            port: 0,
            format: StreamFormat::Fmp4,
            audio_filter: None,
        }
    }

    #[test]
    fn only_an_h264_source_takes_the_direct_transcode() {
        assert!(codec_name_is_h264("h264\n"));
        assert!(codec_name_is_h264(" H264 "));
        assert!(!codec_name_is_h264("mpeg4"));
        assert!(!codec_name_is_h264("hevc"));
        // A probe that cannot run (or a missing file) is not a hardware
        // transcode candidate: the frame graph is the safe answer.
        assert!(!source_is_h264(Path::new(
            "/no/such/file-for-engine-h264-test.mp4"
        )));
    }

    #[test]
    fn a_direct_run_needs_vaapi_an_empty_plan_and_muxed_sound() {
        let plan = VideoPlan::new();
        assert!(
            direct_candidate(
                HwEncoder::Vaapi,
                &direct_source(),
                &[direct_sink()],
                &plan,
                false,
                true,
                false,
                true,
            )
            .is_some(),
            "the plain stream plan takes the direct path"
        );
        let filtered = SinkSpec::Stream {
            port: 0,
            format: StreamFormat::Fmp4,
            audio_filter: Some("acompressor=threshold=-18dB:ratio=2".to_string()),
        };
        assert!(
            direct_candidate(
                HwEncoder::Vaapi,
                &direct_source(),
                &[filtered],
                &plan,
                false,
                true,
                false,
                true,
            )
            .is_some(),
            "an audio EQ/normalization chain rides the direct transcode"
        );
        assert!(
            direct_candidate(
                HwEncoder::Qsv,
                &direct_source(),
                &[direct_sink()],
                &plan,
                false,
                true,
                false,
                true,
            )
            .is_none(),
            "a machine without a hardware encoder keeps the frame graph"
        );
        assert!(
            direct_candidate(
                HwEncoder::Vaapi,
                &direct_source(),
                &[direct_sink()],
                &plan,
                false,
                false,
                false,
                true,
            )
            .is_some(),
            "an audio-engine master still takes the direct transcode: one ffmpeg process paces itself at the source rate, so no frame goes through RGBA"
        );
        assert!(
            direct_candidate(
                HwEncoder::Vaapi,
                &direct_source(),
                &[direct_sink()],
                &plan,
                true,
                true,
                false,
                true,
            )
            .is_none(),
            "an overlay is a CPU stage"
        );
        assert!(
            direct_candidate(
                HwEncoder::Vaapi,
                &direct_source(),
                &[direct_sink()],
                &plan,
                false,
                true,
                true,
                true,
            )
            .is_none(),
            "a recording is a CPU stage"
        );
        assert!(
            direct_candidate(
                HwEncoder::Vaapi,
                &direct_source(),
                &[direct_sink()],
                &plan,
                false,
                true,
                false,
                false,
            )
            .is_none(),
            "playback speed is a CPU stage"
        );
        let mut busy = VideoPlan::new();
        busy.push_geometry(GeometryOp::Rotate { turns: 1 });
        assert!(
            direct_candidate(
                HwEncoder::Vaapi,
                &direct_source(),
                &[direct_sink()],
                &busy,
                false,
                true,
                false,
                true,
            )
            .is_none(),
            "geometry keeps the frame graph"
        );
    }

    #[test]
    fn direct_arguments_always_pin_an_nv12_surface() {
        let plain = DirectRun {
            path: PathBuf::from("/videos/film.avi"),
            width: 1280,
            height: 720,
            fps: FrameRate::hz(24),
            scale: false,
            drop_fps: false,
            audio: true,
            audio_filter: None,
            port: 0,
            encoder: HwEncoder::Vaapi,
        };
        let text = direct_transcode_arguments(&plain, 0.0).join(" ");
        assert!(
            text.contains("-vf scale_vaapi=format=nv12"),
            "a run that needs no scale still names the encoder's nv12 surface: {text}"
        );
        assert_eq!(
            text.matches("-vf ").count(),
            1,
            "exactly one filter chain names the surface: {text}"
        );
        assert!(
            !text.contains("hwupload"),
            "the upload stays on the GPU: {text}"
        );
        let scaled = DirectRun {
            scale: true,
            ..plain
        };
        let text = direct_transcode_arguments(&scaled, 0.0).join(" ");
        assert!(
            text.contains("-vf scale_vaapi=w=1280:h=720:format=nv12"),
            "a scaled run converts to nv12 in the same pass: {text}"
        );
    }

    #[test]
    fn direct_arguments_decode_scale_and_encode_on_the_gpu() {
        let run = DirectRun {
            path: PathBuf::from("/videos/film.mp4"),
            width: 1280,
            height: 720,
            fps: FrameRate::hz(24),
            scale: true,
            drop_fps: true,
            audio: true,
            audio_filter: Some("equalizer=f=1000:t=q:w=1:g=2.00".to_string()),
            port: 0,
            encoder: HwEncoder::Vaapi,
        };
        let arguments = direct_transcode_arguments(&run, 12.5);
        let text = arguments.join(" ");
        assert!(
            text.contains("-ss 12.500 -re -hwaccel vaapi -hwaccel_output_format vaapi -i /videos/film.mp4"),
            "the seek and the pacing are input options: {text}"
        );
        assert!(text.contains("scale_vaapi=w=1280:h=720"), "{text}");
        assert!(text.contains("-r 24/1"), "{text}");
        assert!(text.contains("-map 0:a:0? -af equalizer=f=1000:t=q:w=1:g=2.00 -c:a aac"), "{text}");
        assert!(text.contains("-c:v h264_vaapi"), "{text}");
        assert!(text.contains("-movflags frag_keyframe+empty_moov+default_base_moof"), "{text}");
        assert!(text.ends_with("pipe:1"), "{text}");
        assert!(!text.contains("hwupload"), "the frames never leave the GPU: {text}");
        assert!(!text.contains("rawvideo"), "no RGBA frame crosses a pipe: {text}");
    }

    #[test]
    fn direct_arguments_skip_a_needless_scale_and_rate() {
        let run = DirectRun {
            path: PathBuf::from("/videos/film.mp4"),
            width: 1920,
            height: 1080,
            fps: FrameRate::hz(60),
            scale: false,
            drop_fps: false,
            audio: false,
            audio_filter: None,
            port: 0,
            encoder: HwEncoder::Vaapi,
        };
        let text = direct_transcode_arguments(&run, 0.0).join(" ");
        assert!(
            text.contains("-vf scale_vaapi=format=nv12"),
            "a run that needs no scale still names the encoder's nv12 surface: {text}"
        );
        assert!(!text.contains(" -r "), "{text}");
        assert!(text.contains("-an"), "{text}");
        assert!(!text.contains("-ss"), "{text}");
    }

    #[test]
    fn a_software_direct_run_is_one_libx264_process_with_no_gpu_stage() {
        let run = DirectRun {
            path: PathBuf::from("/videos/film.avi"),
            width: 1280,
            height: 720,
            fps: FrameRate::hz(24),
            scale: true,
            drop_fps: false,
            audio: true,
            audio_filter: None,
            port: 0,
            encoder: HwEncoder::Software,
        };
        let text = direct_transcode_arguments(&run, 0.0).join(" ");
        assert!(
            text.contains("-c:v libx264"),
            "the software run encodes with libx264: {text}"
        );
        assert!(text.contains("-pix_fmt yuv420p"), "{text}");
        assert!(
            text.contains("-vf scale=w=1280:h=720"),
            "the scale runs on the CPU, not on a VA-API surface: {text}"
        );
        assert!(
            !text.contains("hwaccel") && !text.contains("vaapi"),
            "a machine without a render node never names one: {text}"
        );
        assert!(
            text.contains("-movflags frag_keyframe+empty_moov+default_base_moof"),
            "the same fMP4 contract the browser and the native shell read: {text}"
        );
        assert!(text.ends_with("pipe:1"), "{text}");
    }
}
