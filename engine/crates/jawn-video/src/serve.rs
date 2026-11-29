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

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use serde_json::{json, Map, Value};

use crate::plan::{PlanProblem, PlanRepair};
use crate::sink::{PngFileSink, PreviewSink, Sink};
use crate::source::{FrameRate, Source, TestPatternSource};
use crate::{
    pts_ns_to_samples, FfmpegSource, Frame, FrameContext, GeometryOp, GeometryPlan, Insert,
    ScaleMode, TimelineOp, TimelinePlan, TimelineStage, VideoPlan, WipeDirection,
};
#[cfg(feature = "gst")]
use crate::GstSource;

/// Samples per second in the master clock when a `clock` command omits `rate`.
const DEFAULT_MASTER_RATE: u32 = 48_000;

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
}

impl SourceSpec {
    /// The name a status line reports before the worker's own source exists.
    fn display_name(&self) -> &'static str {
        match self {
            SourceSpec::Ffmpeg { .. } => "ffmpeg",
            #[cfg(feature = "gst")]
            SourceSpec::Gst { .. } => "gst",
            SourceSpec::Test { .. } => "test-pattern",
        }
    }

    /// The frame shape the source will produce.
    fn dimensions(&self) -> (u32, u32) {
        match self {
            SourceSpec::Ffmpeg { width, height, .. } => (*width, *height),
            #[cfg(feature = "gst")]
            SourceSpec::Gst { width, height, .. } => (*width, *height),
            SourceSpec::Test { width, height, .. } => (*width, *height),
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
}

/// The state a running worker publishes to the control thread.
struct SharedInner {
    /// The inserts the worker builds its pipeline from.
    video_plan: VideoPlan,
    /// The sinks the worker builds, replaced when a new plan arrives.
    sinks: Vec<SinkSpec>,
    /// Bumped whenever the inserts change (`plan` or `param`).
    pipeline_generation: u64,
    /// Bumped only by `plan`, so a sink is not rebound for a `param`.
    sink_generation: u64,
    /// Frames written since the run started.
    frames: u64,
    /// True while the worker is alive.
    running: bool,
    /// The last source or sink failure, for a status line.
    last_error: Option<String>,
    /// The running source's wire name.
    source_name: String,
    /// The live sinks and their bound ports.
    sink_status: Vec<SinkStatus>,
    /// The audio engine's current master sample, or `None` for the wall clock.
    master_sample: Option<u64>,
    /// Samples per second in `master_sample`.
    rate: u32,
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
    /// The state a worker publishes.
    shared: Arc<Shared>,
    /// Set to ask the worker to stop at its next check.
    stop: Arc<AtomicBool>,
    /// The worker, while one exists.
    worker: Option<JoinHandle<()>>,
}

impl Engine {
    /// A stopped engine with no plan.
    pub fn new() -> Self {
        Self {
            source: None,
            sinks: Vec::new(),
            inserts: VideoPlan::new(),
            shared: Arc::new(Shared {
                inner: Mutex::new(SharedInner {
                    video_plan: VideoPlan::new(),
                    sinks: Vec::new(),
                    pipeline_generation: 0,
                    sink_generation: 0,
                    frames: 0,
                    running: false,
                    last_error: None,
                    source_name: String::new(),
                    sink_status: Vec::new(),
                    master_sample: None,
                    rate: DEFAULT_MASTER_RATE,
                }),
            }),
            stop: Arc::new(AtomicBool::new(false)),
            worker: None,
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
    fn adopt_plan(&mut self, source: SourceSpec, sinks: Vec<SinkSpec>, inserts: VideoPlan) {
        self.reap_if_finished();
        {
            let mut inner = lock(&self.shared);
            inner.video_plan = inserts.clone();
            inner.sinks = sinks.clone();
            inner.pipeline_generation += 1;
            inner.sink_generation += 1;
            if !inner.running {
                inner.source_name = source.display_name().to_string();
                inner.sink_status = sink_specs_to_status(&sinks);
                inner.frames = 0;
                inner.last_error = None;
            }
        }
        self.source = Some(source);
        self.sinks = sinks;
        self.inserts = inserts;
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
        None => return error_line("video needs \"action\": plan, start, stop, clock or status"),
    };
    match action {
        "plan" => plan_command(engine, object),
        "start" => start_command(engine),
        "stop" => stop_command(engine),
        "clock" => clock_command(engine, object),
        "status" => status_command(engine),
        other => error_line(format_args!(
            "unknown video action {other:?}; expected plan, start, stop, clock or status"
        )),
    }
}

/// `{"cmd":"video","action":"plan","plan":{...}}`: replace the stored plan.
fn plan_command(engine: &mut Engine, object: &Map<String, Value>) -> String {
    let plan = match object.get("plan").and_then(Value::as_object) {
        Some(plan) => plan,
        None => return error_line("video plan needs a \"plan\" object"),
    };
    let source = match parse_source(plan) {
        Ok(source) => source,
        Err(message) => return error_line(message),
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
    let sinks = match parse_sinks(plan) {
        Ok(sinks) => sinks,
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
    engine.adopt_plan(source, sinks, inserts);

    json!({
        "ok": 1,
        "source": source_name,
        "inserts": engine.inserts.names(),
        "geometry": engine.inserts.geometry_names(),
        "timeline": engine.inserts.timeline_names(),
        "sinks": sink_specs_json(&engine.sinks),
        "dropped": dropped_json(&repair),
        "clamped": clamped_json(&repair),
        "problems": problems_json(&problems),
        "repair": repair.to_string(),
        "running": engine.is_running(),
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
        inner.pipeline_generation += 1;
        inner.sink_generation += 1;
        inner.frames = 0;
        inner.last_error = None;
        inner.running = true;
        inner.source_name = source.display_name().to_string();
        inner.sink_status = sink_specs_to_status(&sinks);
    }
    engine.inserts = inserts;
    engine.stop.store(false, Ordering::SeqCst);

    let shared = Arc::clone(&engine.shared);
    let stop = Arc::clone(&engine.stop);
    let worker_source = source.clone();
    let worker_sinks = sinks.clone();
    let spawned = thread::Builder::new()
        .name("jawn-video".to_string())
        .spawn(move || run_worker(worker_source, worker_sinks, shared, stop));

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
            inner.last_error = Some(format!("could not spawn the video worker: {error}"));
            drop(inner);
            error_line(format_args!("could not spawn the video worker: {error}"))
        }
    }
}

/// `{"cmd":"video","action":"stop"}`: ask the worker to stop and join it.
///
/// Idempotent: stopping a stopped engine answers `ok:1` and `running:false`.
fn stop_command(engine: &mut Engine) -> String {
    engine.stop.store(true, Ordering::SeqCst);
    if let Some(handle) = engine.worker.take() {
        let _ = handle.join();
    }
    {
        let mut inner = lock(&engine.shared);
        inner.running = false;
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
        .map(|status| match status.port {
            Some(port) => json!({ "name": &status.name, "port": port }),
            None => json!({ "name": &status.name }),
        })
        .collect();
    let clock = json!({
        "mode": if inner.master_sample.is_some() { "master" } else { "wall" },
        "master_sample": inner.master_sample,
        "rate": inner.rate,
    });
    json!({
        "ok": 1,
        "running": running,
        "frames": inner.frames,
        "source": source,
        "sinks": sinks,
        "inserts": engine.inserts.names(),
        "geometry": engine.inserts.geometry_names(),
        "timeline": engine.inserts.timeline_names(),
        "controls": inserts_json(&engine.inserts),
        "clock": clock,
        "last_error": &inner.last_error,
    })
    .to_string()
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
        return error_line("param name must be \"<effect>.<control>\", for example \"brightness.level\"");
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
fn parse_source(plan: &Map<String, Value>) -> Result<SourceSpec, String> {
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
            // The design's default: a finite pattern is easier to reason about
            // than an endless one, and a caller can say how many it wants.
            let frames = optional_u64(source, "frames")?.or(Some(30));
            validate_dimensions(width, height)?;
            Ok(SourceSpec::Test {
                width,
                height,
                fps,
                frames,
            })
        }
        "ffmpeg" => resolve_ffmpeg(source),
        "gst" => resolve_gst(source),
        other => Err(format!(
            "unknown source kind {other:?}; expected \"ffmpeg\", \"gst\" or \"test\""
        )),
    }
}

/// Resolve an ffmpeg source, probing only the fields the caller left out.
fn resolve_ffmpeg(source: &Map<String, Value>) -> Result<SourceSpec, String> {
    let path = required_path(source)?;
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
    })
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
    Err("the \"gst\" source needs this engine built with the gst feature; use \"ffmpeg\" instead"
        .to_string())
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
    let array = value
        .as_array()
        .ok_or("\"inserts\" must be an array")?;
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
        inserts.push(insert);
    }
    Ok(VideoPlan::with_inserts(inserts))
}

/// Parse the optional `geometry` object into its ordered ops.
fn parse_geometry(plan: &Map<String, Value>) -> Result<Option<GeometryPlan>, String> {
    let Some(value) = plan.get("geometry") else {
        return Ok(None);
    };
    if value.is_null() {
        return Ok(None);
    }
    let object = value
        .as_object()
        .ok_or("\"geometry\" must be an object")?;
    let array = object
        .get("ops")
        .and_then(Value::as_array)
        .ok_or("geometry needs an \"ops\" array")?;
    if array.is_empty() {
        return Ok(None);
    }

    let mut ops = Vec::with_capacity(array.len());
    for item in array {
        let object = item.as_object().ok_or("each geometry op must be an object")?;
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
    let object = value
        .as_object()
        .ok_or("\"timeline\" must be an object")?;
    let array = object
        .get("ops")
        .and_then(Value::as_array)
        .ok_or("timeline needs an \"ops\" array")?;
    if array.is_empty() {
        return Ok(None);
    }

    let mut ops = Vec::with_capacity(array.len());
    for item in array {
        let object = item.as_object().ok_or("each timeline op must be an object")?;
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

fn control_i64(
    controls: &Map<String, Value>,
    key: &str,
    default: i64,
) -> Result<i64, String> {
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
            format!("unknown wipe direction {name:?}; expected \"left\", \"right\", \"up\" or \"down\"")
        }),
        Some(value) => {
            let number = value_to_i64(value)?;
            WipeDirection::from_control(number).ok_or_else(|| {
                "wipe direction must be 0 (left), 1 (right), 2 (up) or 3 (down)".to_string()
            })
        }
    }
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
                    "unknown sink kind {other:?}; expected \"preview\" or \"png\""
                ))
            }
        }
    }
    Ok(sinks)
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

/// Reject a zero dimension before a source is built.
fn validate_dimensions(width: u32, height: u32) -> Result<(), String> {
    if width == 0 || height == 0 {
        Err("the source needs a non-zero width and height".to_string())
    } else {
        Ok(())
    }
}

// --- reply helpers ----------------------------------------------------------

/// One compact error object.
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
            },
            SinkSpec::Png { .. } => SinkStatus {
                name: "png-file".to_string(),
                port: None,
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
fn build_source(spec: &SourceSpec) -> Result<Box<dyn Source>, String> {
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
        } => FfmpegSource::new(path, *width, *height, *fps)
            .map(|source| Box::new(source) as Box<dyn Source>)
            .map_err(|error| error.to_string()),
        #[cfg(feature = "gst")]
        SourceSpec::Gst {
            path,
            width,
            height,
            fps,
        } => build_gst_source(path, *width, *height, *fps),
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

/// Bind every sink, reporting the actual preview port.
fn build_sinks(specs: &[SinkSpec]) -> Result<(Vec<Box<dyn Sink>>, Vec<SinkStatus>), String> {
    let mut sinks: Vec<Box<dyn Sink>> = Vec::with_capacity(specs.len());
    let mut status = Vec::with_capacity(specs.len());
    for spec in specs {
        match spec {
            SinkSpec::Png { dir, prefix } => {
                sinks.push(Box::new(PngFileSink::new(dir.clone(), prefix.clone())));
                status.push(SinkStatus {
                    name: "png-file".to_string(),
                    port: None,
                });
            }
            SinkSpec::Preview { port } => {
                let sink = PreviewSink::bind(*port).map_err(|error| error.to_string())?;
                let bound = sink.local_addr().ok().map(|address| address.port());
                sinks.push(Box::new(sink));
                status.push(SinkStatus {
                    name: "preview".to_string(),
                    port: bound,
                });
            }
        }
    }
    Ok((sinks, status))
}

/// The wall time one frame occupies at `fps`.
fn frame_duration(fps: &FrameRate) -> Duration {
    let numerator = u128::from(fps.numerator).max(1);
    let denominator = u128::from(fps.denominator);
    let nanos = 1_000_000_000u128 * denominator / numerator;
    Duration::from_nanos(u64::try_from(nanos).unwrap_or(u64::MAX))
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
/// `target` is the frame's `pts` in master samples (a negative preroll clamps
/// to zero), `master` is the audio engine's current position and `frame_samples`
/// is the frame's own length. The master may sit anywhere from the target to one
/// frame past it and the frame is still on time; later than that it is too old
/// to show. The behind condition uses a zero slack, so any deficit holds and the
/// poll interval bounds the overshoot.
fn clock_decision(target: i64, master: u64, frame_samples: u64) -> ClockDecision {
    let target = target.max(0) as u64;
    let window_end = target.saturating_add(frame_samples);
    if master < target {
        ClockDecision::Hold
    } else if master > window_end {
        ClockDecision::Drop
    } else {
        ClockDecision::Present
    }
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

/// Publish the end of a run.
fn finish_worker(shared: &Shared, frames: u64, error: Option<String>) {
    let mut inner = lock(shared);
    inner.frames = frames;
    inner.running = false;
    if let Some(error) = error {
        inner.last_error = Some(error);
    }
}

/// The frame loop: pull, apply, write every sink, pace, repeat.
///
/// The source, the pipeline and the sinks all belong to this thread. A change
/// from the control thread is picked up between frames: a `param` rebuilds the
/// pipeline only, while a new `plan` also finishes the old sinks and binds the
/// new ones (a PNG sink therefore restarts at frame zero — the simple rule the
/// design asks for).
fn run_worker(
    source_spec: SourceSpec,
    initial_sinks: Vec<SinkSpec>,
    shared: Arc<Shared>,
    stop: Arc<AtomicBool>,
) {
    let mut source = match build_source(&source_spec) {
        Ok(source) => source,
        Err(message) => {
            finish_worker(&shared, 0, Some(message));
            return;
        }
    };
    let info = source.describe();
    let (mut sinks, mut sink_status) = match build_sinks(&initial_sinks) {
        Ok(built) => built,
        Err(message) => {
            finish_worker(&shared, 0, Some(message));
            return;
        }
    };

    let (mut seen_pipeline, mut seen_sinks) = {
        let mut inner = lock(&shared);
        inner.source_name = source.name().to_string();
        inner.sink_status = std::mem::take(&mut sink_status);
        (inner.pipeline_generation, inner.sink_generation)
    };
    let mut pipeline = {
        let inner = lock(&shared);
        inner.video_plan.pipeline()
    };
    let (mut geometry, mut timeline) = {
        let inner = lock(&shared);
        (
            inner.video_plan.geometry.clone(),
            TimelineStage::new(inner.video_plan.timeline.clone().unwrap_or_default()),
        )
    };

    let mut frames: u64 = 0;
    let mut frame_index: u64 = 0;
    let mut last_output: Option<Frame> = None;
    let step = frame_duration(&info.fps);
    let mut deadline = Instant::now();
    // A frame held back by the master clock waits here across loop iterations,
    // so a hold re-evaluates the same frame instead of decoding the next one.
    let mut pending: Option<Frame> = None;
    let mut master_mode = false;

    while !stop.load(Ordering::SeqCst) {
        let (pipeline_generation, sink_generation, new_sinks) = {
            let inner = lock(&shared);
            (
                inner.pipeline_generation,
                inner.sink_generation,
                inner.sinks.clone(),
            )
        };

        if pipeline_generation != seen_pipeline {
            let (new_pipeline, new_geometry) = {
                let inner = lock(&shared);
                (
                    inner.video_plan.pipeline(),
                    inner.video_plan.geometry.clone(),
                )
            };
            pipeline = new_pipeline;
            geometry = new_geometry;
            seen_pipeline = pipeline_generation;
        }

        if sink_generation != seen_sinks {
            for sink in sinks.iter_mut() {
                let _ = sink.finish();
            }
            drop(sinks);
            match build_sinks(&new_sinks) {
                Ok((new_sinks, new_status)) => {
                    sinks = new_sinks;
                    let mut inner = lock(&shared);
                    inner.sink_status = new_status;
                    // A new plan starts a new timeline run.
                    timeline = TimelineStage::new(
                        inner.video_plan.timeline.clone().unwrap_or_default(),
                    );
                    geometry = inner.video_plan.geometry.clone();
                    seen_sinks = sink_generation;
                    drop(inner);
                    last_output = None;
                    frame_index = 0;
                }
                Err(message) => {
                    finish_worker(&shared, frames, Some(message));
                    return;
                }
            }
        }

        let mut frame = match pending.take() {
            Some(frame) => frame,
            None => match source.next_frame() {
                Ok(Some(frame)) => frame,
                Ok(None) => break,
                Err(error) => {
                    finish_worker(&shared, frames, Some(error.to_string()));
                    return;
                }
            },
        };

        // The master clock is read every frame, so a `clock` update takes
        // effect on the next one without restarting the worker.
        let (master_sample, rate) = {
            let inner = lock(&shared);
            (inner.master_sample, inner.rate)
        };
        if let Some(master) = master_sample {
            master_mode = true;
            let samples_per_frame = frame_samples(&info.fps, rate);
            let target = pts_ns_to_samples(frame.pts(), rate);
            match clock_decision(target, master, samples_per_frame) {
                ClockDecision::Hold => {
                    pending = Some(frame);
                    if !sleep_until(
                        Instant::now() + Duration::from_millis(2),
                        &stop,
                    ) {
                        break;
                    }
                    continue;
                }
                // Too old to show: advance without touching the sinks.
                ClockDecision::Drop => continue,
                ClockDecision::Present => {}
            }
        } else if master_mode {
            // Back on the wall clock: restart the deadline so the frames held
            // behind the master do not burst out at once.
            master_mode = false;
            deadline = Instant::now();
        }

        if let Some(plan) = &geometry {
            frame = match plan.apply(frame) {
                Ok(frame) => frame,
                Err(error) => {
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
        let output = match timeline.apply(frame, &context) {
            Some(output) => {
                last_output = Some(output.clone());
                Some(output)
            }
            None => last_output.as_ref().map(|previous| {
                let mut held = previous.clone();
                held.set_pts(current_pts);
                held
            }),
        };

        if let Some(frame) = output {
            let mut failure = None;
            for sink in sinks.iter_mut() {
                if let Err(error) = sink.write(&frame) {
                    failure = Some(error.to_string());
                    break;
                }
            }
            if let Some(message) = failure {
                for sink in sinks.iter_mut() {
                    let _ = sink.finish();
                }
                finish_worker(&shared, frames, Some(message));
                return;
            }

            frames += 1;
            {
                let mut inner = lock(&shared);
                inner.frames = frames;
            }
        }

        // With no master sample a monotonic deadline paces the graph to the
        // plan's rate. In master mode the next iteration re-reads the clock and
        // holds or drops, so a frame duration is never slept blindly.
        if master_sample.is_none() {
            deadline += step;
            if !sleep_until(deadline, &stop) {
                break;
            }
        }
    }

    for sink in sinks.iter_mut() {
        let _ = sink.finish();
    }
    finish_worker(&shared, frames, None);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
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

        let started = reply(&handle_line(&mut engine, r#"{"cmd":"video","action":"start"}"#));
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

        let stopped = reply(&handle_line(&mut engine, r#"{"cmd":"video","action":"stop"}"#));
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
        assert!(missing["error"]
            .as_str()
            .unwrap_or("")
            .contains("nope"));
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

        let started = reply(&handle_line(&mut engine, r#"{"cmd":"video","action":"start"}"#));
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
        let stopped = reply(&handle_line(&mut engine, r#"{"cmd":"video","action":"stop"}"#));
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
        // A frame that targets sample 1000 and lasts 100 samples.
        assert_eq!(clock_decision(1000, 999, 100), ClockDecision::Hold);
        assert_eq!(clock_decision(1000, 1000, 100), ClockDecision::Present);
        assert_eq!(clock_decision(1000, 1050, 100), ClockDecision::Present);
        assert_eq!(clock_decision(1000, 1100, 100), ClockDecision::Present);
        assert_eq!(clock_decision(1000, 1101, 100), ClockDecision::Drop);
        // A negative preroll clamps its target to zero.
        assert_eq!(clock_decision(-500, 0, 100), ClockDecision::Present);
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
}
