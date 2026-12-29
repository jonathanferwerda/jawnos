//! WebAudio graph core for `jawn-web` (A7).
//!
//! `AudioContext` owns a small stereo-aware audio graph: oscillator and buffer
//! sources, gain, filter, delay, analyser, wave shaper, stereo/spatial panners,
//! channel merger/splitter, dynamics compressor, convolver and the destination,
//! with `connect`/`disconnect`, `start`/`stop` and block `render(frames)`.
//! Connections reject self-loops, cycles, destination-as-source and
//! oscillator-as-destination. Host functions (`__jawn_audio_*`) and
//! `JAWNOS_WEB_AUDIO_SHIM_JS` (`jawnosWebAudio`) expose the graph to page
//! script. `render_stereo` carries left/right channels through panners and
//! channel nodes so `StereoPannerNode` gains apply in a stereo-aware render,
//! and `AudioSink`/`RecordingAudioSink` plus `render_to_sink`/`present` form
//! the `jawn-audio` device boundary; `Automation` schedules `setValueAtTime`,
//! linear/exponential ramps, `setTargetAtTime` and `cancelScheduledValues`
//! over the oscillator frequency and gain parameters.
//!
//! `OfflineAudioContext` is tracked, not implemented yet: offline rendering
//! reuses this graph synchronously once a demand-driven render clock lands.

use std::cell::RefCell;
use std::collections::BTreeMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use crate::runtime::{JsError, JsRuntime, JsValue};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Waveform {
    Sine,
    Square,
    Sawtooth,
    Triangle,
}

impl Waveform {
    fn parse(name: &str) -> Option<Waveform> {
        Some(match name.trim().to_ascii_lowercase().as_str() {
            "sine" => Waveform::Sine,
            "square" => Waveform::Square,
            "sawtooth" => Waveform::Sawtooth,
            "triangle" => Waveform::Triangle,
            _ => return None,
        })
    }

    fn sample(self, phase: f64) -> f64 {
        match self {
            Waveform::Sine => (phase * std::f64::consts::TAU).sin(),
            Waveform::Square => {
                if phase < 0.5 {
                    1.0
                } else {
                    -1.0
                }
            }
            Waveform::Sawtooth => 2.0 * phase - 1.0,
            Waveform::Triangle => {
                if phase < 0.5 {
                    4.0 * phase - 1.0
                } else {
                    3.0 - 4.0 * phase
                }
            }
        }
    }
}

/// Biquad filter response shape for `create_biquad_filter`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FilterKind {
    Lowpass,
    Highpass,
    Bandpass,
}

impl FilterKind {
    pub fn as_str(self) -> &'static str {
        match self {
            FilterKind::Lowpass => "lowpass",
            FilterKind::Highpass => "highpass",
            FilterKind::Bandpass => "bandpass",
        }
    }

    fn parse(name: &str) -> Option<FilterKind> {
        Some(match name.trim().to_ascii_lowercase().as_str() {
            "lowpass" | "low-pass" => FilterKind::Lowpass,
            "highpass" | "high-pass" => FilterKind::Highpass,
            "bandpass" | "band-pass" => FilterKind::Bandpass,
            _ => return None,
        })
    }
}

/// Direct-form-II transposed biquad state for one filter node.
#[derive(Clone, Debug, PartialEq)]
struct BiquadState {
    cached: Option<(FilterKind, f64, f64)>,
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    s1: f64,
    s2: f64,
}

impl BiquadState {
    fn new() -> BiquadState {
        BiquadState {
            cached: None,
            b0: 1.0,
            b1: 0.0,
            b2: 0.0,
            a1: 0.0,
            a2: 0.0,
            s1: 0.0,
            s2: 0.0,
        }
    }

    fn recalc(&mut self, kind: FilterKind, frequency: f64, q: f64, sample_rate: u32) {
        let sample_rate = sample_rate.max(1) as f64;
        let frequency = frequency.clamp(10.0, (sample_rate / 2.0 - 1.0).max(10.0));
        let q = q.clamp(0.0001, 1000.0);
        let w0 = std::f64::consts::TAU * frequency / sample_rate;
        let (sin_w0, cos_w0) = w0.sin_cos();
        let alpha = sin_w0 / (2.0 * q);
        let a0 = 1.0 + alpha;
        let (b0, b1, b2) = match kind {
            FilterKind::Lowpass => ((1.0 - cos_w0) / 2.0, 1.0 - cos_w0, (1.0 - cos_w0) / 2.0),
            FilterKind::Highpass => ((1.0 + cos_w0) / 2.0, -(1.0 + cos_w0), (1.0 + cos_w0) / 2.0),
            FilterKind::Bandpass => (alpha, 0.0, -alpha),
        };
        self.b0 = b0 / a0;
        self.b1 = b1 / a0;
        self.b2 = b2 / a0;
        self.a1 = (-2.0 * cos_w0) / a0;
        self.a2 = (1.0 - alpha) / a0;
        self.cached = Some((kind, frequency, q));
    }

    fn process(&mut self, input: f64, kind: FilterKind, frequency: f64, q: f64, sample_rate: u32) -> f64 {
        let key = (kind, frequency.clamp(10.0, (sample_rate.max(1) as f64 / 2.0 - 1.0).max(10.0)), q.clamp(0.0001, 1000.0));
        if self.cached != Some(key) {
            self.recalc(kind, frequency, q, sample_rate);
        }
        let output = self.b0 * input + self.s1;
        self.s1 = self.b1 * input - self.a1 * output + self.s2;
        self.s2 = self.b2 * input - self.a2 * output;
        output
    }
}

/// One node's delay line (fractional delay reads, bounded max length).
#[derive(Clone, Debug, PartialEq)]
struct DelayState {
    buffer: Vec<f64>,
    position: usize,
}

impl DelayState {
    fn new(frames: usize) -> DelayState {
        DelayState {
            buffer: vec![0.0; frames.max(1)],
            position: 0,
        }
    }

    fn process(&mut self, input: f64, delay_seconds: f64, sample_rate: u32) -> f64 {
        let length = self.buffer.len();
        let delay_frames = (delay_seconds.max(0.0) * sample_rate.max(1) as f64)
            .min((length - 1) as f64);
        let whole = delay_frames.floor() as usize;
        let fraction = delay_frames - whole as f64;
        let read = |buffer: &[f64], position: usize, offset: usize| -> f64 {
            let index = (position + length - (offset % length)) % length;
            buffer[index]
        };
        let output = if fraction > 1e-9 {
            read(&self.buffer, self.position, whole) * (1.0 - fraction)
                + read(&self.buffer, self.position, whole + 1) * fraction
        } else {
            read(&self.buffer, self.position, whole)
        };
        self.buffer[self.position] = input;
        self.position = (self.position + 1) % length;
        output
    }
}

/// One scheduled change to an automatable audio parameter.
#[derive(Clone, Debug, PartialEq)]
pub enum AutomationEvent {
    SetValueAtTime { value: f64, time: f64 },
    LinearRampToValueAtTime { value: f64, time: f64 },
    ExponentialRampToValueAtTime { value: f64, time: f64 },
    SetTargetAtTime { target: f64, time: f64, time_constant: f64 },
}

impl AutomationEvent {
    fn time(&self) -> f64 {
        match self {
            AutomationEvent::SetValueAtTime { time, .. }
            | AutomationEvent::LinearRampToValueAtTime { time, .. }
            | AutomationEvent::ExponentialRampToValueAtTime { time, .. }
            | AutomationEvent::SetTargetAtTime { time, .. } => *time,
        }
    }

    fn ramp_target(&self) -> Option<(f64, bool)> {
        match self {
            AutomationEvent::LinearRampToValueAtTime { value, .. } => Some((*value, false)),
            AutomationEvent::ExponentialRampToValueAtTime { value, .. } => Some((*value, true)),
            _ => None,
        }
    }
}

/// A time-sorted automation schedule for one parameter.
#[derive(Clone, Debug, Default, PartialEq)]
struct Automation {
    events: Vec<AutomationEvent>,
}

impl Automation {
    fn insert(&mut self, event: AutomationEvent) {
        let time = event.time();
        let position = self
            .events
            .partition_point(|existing| existing.time() <= time);
        self.events.insert(position, event);
    }

    fn cancel_from(&mut self, time: f64) {
        self.events.retain(|event| event.time() < time);
    }

    fn value_at(&self, base: f64, time: f64) -> f64 {
        let mut value = base;
        let mut prev_time = 0.0;
        let mut index = 0usize;
        while index < self.events.len() {
            let event = &self.events[index];
            let event_time = event.time();
            if event_time > time {
                if let Some((target, exponential)) = event.ramp_target() {
                    let span = event_time - prev_time;
                    if span > 0.0 && time > prev_time {
                        let fraction = (time - prev_time) / span;
                        value = if exponential && value > 0.0 && target > 0.0 {
                            value * (target / value).powf(fraction)
                        } else {
                            value + (target - value) * fraction
                        };
                    }
                }
                break;
            }
            match event {
                AutomationEvent::SetValueAtTime { value: next, .. }
                | AutomationEvent::LinearRampToValueAtTime { value: next, .. }
                | AutomationEvent::ExponentialRampToValueAtTime { value: next, .. } => {
                    value = *next;
                }
                AutomationEvent::SetTargetAtTime {
                    target,
                    time: start,
                    time_constant,
                } => {
                    let next_time = self
                        .events
                        .get(index + 1)
                        .map(|event| event.time())
                        .unwrap_or(time);
                    let until = time.min(next_time);
                    let elapsed = (until - start).max(0.0);
                    value = if *time_constant > 0.0 {
                        target + (value - target) * (-elapsed / time_constant).exp()
                    } else {
                        *target
                    };
                    prev_time = until;
                    index += 1;
                    continue;
                }
            }
            prev_time = event_time;
            index += 1;
        }
        value
    }
}

#[derive(Clone, Debug, PartialEq)]
struct AnalyserState {
    fft_size: usize,
    smoothing: f64,
    samples: Vec<f32>,
    write_pos: usize,
    smoothed: Vec<f64>,
}

impl AnalyserState {
    fn new() -> AnalyserState {
        AnalyserState::with_size(1024)
    }

    fn with_size(fft_size: usize) -> AnalyserState {
        AnalyserState {
            fft_size,
            smoothing: 0.8,
            samples: vec![0.0; fft_size],
            write_pos: 0,
            smoothed: vec![0.0; (fft_size / 2).max(1)],
        }
    }

    fn set_fft_size(&mut self, fft_size: usize) -> bool {
        if !(8..=32_768).contains(&fft_size) || !fft_size.is_power_of_two() {
            return false;
        }
        *self = AnalyserState {
            fft_size,
            smoothing: self.smoothing,
            ..AnalyserState::with_size(fft_size)
        };
        true
    }

    fn push(&mut self, sample: f32) {
        let length = self.samples.len();
        if length == 0 {
            return;
        }
        self.samples[self.write_pos] = sample;
        self.write_pos = (self.write_pos + 1) % length;
    }

    fn time_domain(&self) -> Vec<f32> {
        let length = self.samples.len();
        let mut out = Vec::with_capacity(length);
        for index in 0..length {
            out.push(self.samples[(self.write_pos + index) % length]);
        }
        out
    }

    fn frequency(&mut self) -> Vec<f32> {
        let samples = self.time_domain();
        let magnitudes = fft_magnitudes(&samples);
        for (bin, magnitude) in magnitudes.iter().enumerate() {
            if bin < self.smoothed.len() {
                self.smoothed[bin] =
                    self.smoothing * self.smoothed[bin] + (1.0 - self.smoothing) * magnitude;
            }
        }
        self.smoothed.iter().map(|value| *value as f32).collect()
    }
}

fn fft_magnitudes(samples: &[f32]) -> Vec<f64> {
    let length = samples.len();
    if length == 0 {
        return Vec::new();
    }
    let mut real: Vec<f64> = samples.iter().map(|sample| *sample as f64).collect();
    let mut imag = vec![0.0f64; length];
    let mut j = 0usize;
    for i in 0..length {
        if i < j {
            real.swap(i, j);
            imag.swap(i, j);
        }
        let mut bit = length >> 1;
        while j & bit != 0 {
            j ^= bit;
            bit >>= 1;
        }
        j ^= bit;
    }
    let mut span = 2usize;
    while span <= length {
        let angle = -2.0 * std::f64::consts::PI / span as f64;
        let (step_real, step_imag) = (angle.cos(), angle.sin());
        let mut start = 0usize;
        while start < length {
            let mut cur_real = 1.0f64;
            let mut cur_imag = 0.0f64;
            for offset in 0..span / 2 {
                let u_real = real[start + offset];
                let u_imag = imag[start + offset];
                let v_real = real[start + offset + span / 2] * cur_real
                    - imag[start + offset + span / 2] * cur_imag;
                let v_imag = real[start + offset + span / 2] * cur_imag
                    + imag[start + offset + span / 2] * cur_real;
                real[start + offset] = u_real + v_real;
                imag[start + offset] = u_imag + v_imag;
                real[start + offset + span / 2] = u_real - v_real;
                imag[start + offset + span / 2] = u_imag - v_imag;
                let next_real = cur_real * step_real - cur_imag * step_imag;
                cur_imag = cur_real * step_imag + cur_imag * step_real;
                cur_real = next_real;
            }
            start += span;
        }
        span <<= 1;
    }
    let bins = (length / 2).max(1);
    let mut magnitudes = Vec::with_capacity(bins);
    for bin in 0..bins {
        let scale = if bin == 0 {
            1.0 / length as f64
        } else {
            2.0 / length as f64
        };
        magnitudes.push(real[bin].hypot(imag[bin]) * scale);
    }
    magnitudes
}

fn shape_curve(curve: &[f32], input: f64) -> f64 {
    if curve.is_empty() {
        return input;
    }
    if curve.len() == 1 {
        return curve[0] as f64;
    }
    let x = input.clamp(-1.0, 1.0);
    let position = (x + 1.0) * 0.5 * (curve.len() - 1) as f64;
    let lower = position.floor() as usize;
    let upper = (lower + 1).min(curve.len() - 1);
    let fraction = position - lower as f64;
    let a = curve[lower] as f64;
    let b = curve[upper] as f64;
    a * (1.0 - fraction) + b * fraction
}

/// Equal-power stereo pan gains for a `StereoPannerNode` pan value in -1.0..=1.0.
///
/// Non-finite input collapses to centre; both gains are always finite and in
/// 0.0..=1.0. At pan 0 both gains are `1 / sqrt(2)` (~0.70710678).
pub fn stereo_pan_gains(pan: f64) -> (f64, f64) {
    let pan = if pan.is_finite() {
        pan.clamp(-1.0, 1.0)
    } else {
        0.0
    };
    let angle = (pan + 1.0) * std::f64::consts::FRAC_PI_4;
    (angle.cos(), angle.sin())
}

#[derive(Clone, Debug, PartialEq)]
struct CompressorState {
    envelope: f64,
}

impl CompressorState {
    fn new() -> CompressorState {
        CompressorState { envelope: 1.0 }
    }
}

/// Distance attenuation for a spatial panner at (x, y, z).
pub fn panner_distance_gain(x: f64, y: f64, z: f64) -> f64 {
    let distance = (x * x + y * y + z * z).sqrt();
    if !distance.is_finite() || distance <= 0.0 {
        1.0
    } else {
        (1.0 / distance.max(1.0)).clamp(0.0, 1.0)
    }
}

/// Equal-power azimuth pan (-1..=1) for a spatial panner position.
pub fn panner_azimuth_pan(x: f64, y: f64, z: f64) -> f64 {
    let _ = y;
    let distance = (x * x + z * z).sqrt();
    if !distance.is_finite() || distance <= 0.0 {
        0.0
    } else {
        (x / distance).clamp(-1.0, 1.0)
    }
}

#[derive(Clone, Debug, PartialEq)]
enum NodeKind {
    Oscillator {
        waveform: Waveform,
        frequency: f64,
        frequency_automation: Automation,
    },
    Gain {
        gain: f64,
        gain_automation: Automation,
    },
    BiquadFilter {
        kind: FilterKind,
        frequency: f64,
        q: f64,
        filter_state: RefCell<BiquadState>,
    },
    Delay {
        delay_seconds: f64,
        max_seconds: f64,
        delay_state: RefCell<DelayState>,
    },
    BufferSource {
        buffer: Option<u32>,
        loop_playback: bool,
        offset_seconds: f64,
        playback_rate: f64,
    },
    Analyser {
        analyser_state: RefCell<AnalyserState>,
    },
    WaveShaper {
        curve: Vec<f32>,
    },
    StereoPanner {
        pan: f64,
    },
    DynamicsCompressor {
        threshold_db: f64,
        knee_db: f64,
        ratio: f64,
        attack_s: f64,
        release_s: f64,
        compressor_state: RefCell<CompressorState>,
    },
    Convolver {
        buffer: Option<u32>,
        normalize: bool,
        history: RefCell<Vec<f64>>,
    },
    ChannelMerger {
        channels: u16,
    },
    ChannelSplitter {
        channels: u16,
    },
    Panner {
        x: f64,
        y: f64,
        z: f64,
    },
    Destination,
}

#[derive(Clone, Debug, PartialEq)]
struct AudioNode {
    kind: NodeKind,
    inputs: Vec<u32>,
    started: bool,
    start_frame: Option<u64>,
    stop_frame: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AudioError {
    UnknownNode(u32),
    InvalidConnection(String),
    InvalidBuffer(String),
}

impl fmt::Display for AudioError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            AudioError::UnknownNode(id) => write!(f, "unknown audio node {id}"),
            AudioError::InvalidConnection(reason) => {
                write!(f, "invalid audio connection: {reason}")
            }
            AudioError::InvalidBuffer(reason) => write!(f, "invalid audio buffer: {reason}"),
        }
    }
}

impl std::error::Error for AudioError {}

/// One client-side audio buffer (`createBuffer`/`createBufferSource`).
#[derive(Clone, Debug, PartialEq)]
pub struct AudioBuffer {
    pub channels: u16,
    pub frames: usize,
    pub sample_rate: u32,
    /// Interleaved frame samples (`channels * frames` values).
    pub samples: Vec<f32>,
}

impl AudioBuffer {
    fn mono_sample(&self, frame: usize) -> f64 {
        let channels = self.channels.max(1) as usize;
        if frame >= self.frames {
            return 0.0;
        }
        let mut sum = 0.0;
        for channel in 0..channels {
            sum += self
                .samples
                .get(frame * channels + channel)
                .copied()
                .unwrap_or(0.0) as f64;
        }
        sum / channels as f64
    }
}

pub const MAX_AUDIO_BUFFER_FRAMES: usize = 480_000;

/// One stereo block written to the host audio device sink.
#[derive(Clone, Debug, PartialEq)]
pub struct RenderedAudio {
    pub sample_rate: u32,
    pub channels: u16,
    /// Interleaved samples (`channels` values per frame).
    pub samples: Vec<f32>,
}

/// Host seam for the `jawn-audio` device sink.
pub trait AudioSink {
    fn write(&mut self, block: &RenderedAudio);
}

/// A fake audio device sink that records every rendered block.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct RecordingAudioSink {
    pub blocks: Vec<RenderedAudio>,
}

impl RecordingAudioSink {
    pub fn new() -> RecordingAudioSink {
        RecordingAudioSink::default()
    }

    pub fn blocks(&self) -> &[RenderedAudio] {
        &self.blocks
    }

    pub fn total_frames(&self) -> usize {
        self.blocks
            .iter()
            .map(|block| {
                let channels = block.channels.max(1) as usize;
                block.samples.len() / channels
            })
            .sum()
    }

    pub fn clear(&mut self) {
        self.blocks.clear();
    }
}

impl AudioSink for RecordingAudioSink {
    fn write(&mut self, block: &RenderedAudio) {
        self.blocks.push(block.clone());
    }
}

/// Encode a rendered block as interleaved `f32` little-endian PCM, the wire
/// format `pw-cat`, `pacat` and `aplay` read from their stdin.
pub fn pcm_f32le_bytes(block: &RenderedAudio) -> Vec<u8> {
    let mut bytes = Vec::with_capacity(block.samples.len() * 4);
    for sample in &block.samples {
        bytes.extend_from_slice(&sample.to_le_bytes());
    }
    bytes
}

/// The command line for a real device sink: `JAWN_AUDIO_SINK` when it is set
/// (space-separated; `off`/`0`/`none`/empty disables output), otherwise the
/// first PipeWire/PulseAudio/ALSA player found on `PATH`.
pub fn device_sink_command() -> Option<Vec<String>> {
    if let Ok(spec) = std::env::var("JAWN_AUDIO_SINK") {
        let trimmed = spec.trim();
        if trimmed.is_empty()
            || trimmed == "off"
            || trimmed == "0"
            || trimmed == "none"
        {
            return None;
        }
        let parts: Vec<String> = trimmed.split_whitespace().map(|part| part.to_string()).collect();
        if !parts.is_empty() {
            return Some(parts);
        }
        return None;
    }
    const CANDIDATES: &[(&str, &[&str])] = &[
        (
            "pw-cat",
            &[
                "--playback",
                "--format",
                "f32",
                "--rate",
                "48000",
                "--channels",
                "2",
                "-",
            ],
        ),
        (
            "pacat",
            &[
                "--playback",
                "--format=float32le",
                "--rate=48000",
                "--channels=2",
            ],
        ),
        (
            "aplay",
            &[
                "-q",
                "-f",
                "F32_LE",
                "-c",
                "2",
                "-r",
                "48000",
                "-t",
                "raw",
                "-",
            ],
        ),
    ];
    for (tool, args) in CANDIDATES {
        if which_in_path(tool).is_some() {
            let mut command = vec![(*tool).to_string()];
            command.extend(args.iter().map(|arg| (*arg).to_string()));
            return Some(command);
        }
    }
    None
}

fn which_in_path(name: &str) -> Option<std::path::PathBuf> {
    let path = std::env::var_os("PATH")?;
    for dir in std::env::split_paths(&path) {
        let candidate = dir.join(name);
        if is_executable(&candidate) {
            return Some(candidate);
        }
    }
    None
}

#[cfg(unix)]
fn is_executable(path: &std::path::Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path)
        .map(|meta| meta.is_file() && meta.permissions().mode() & 0o111 != 0)
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn is_executable(path: &std::path::Path) -> bool {
    std::fs::metadata(path).map(|meta| meta.is_file()).unwrap_or(false)
}

/// A device audio sink that pipes interleaved `f32` little-endian PCM to a
/// child player (`pw-cat`, `pacat` or `aplay`).
///
/// This is the jawn-web side of the `jawn-audio` device boundary: the host
/// loop renders the page's WebAudio graph into it each turn. A player that
/// exits or refuses the pipe stops the sink and counts a failure; it never
/// stalls the page.
#[derive(Debug)]
pub struct CommandAudioSink {
    command: Vec<String>,
    child: Option<std::process::Child>,
    stdin: Option<std::process::ChildStdin>,
    blocks: usize,
    frames: usize,
    failures: usize,
}

impl CommandAudioSink {
    /// Spawn the player; its stdin takes interleaved `f32` little-endian PCM.
    pub fn new(command: Vec<String>) -> std::io::Result<CommandAudioSink> {
        use std::process::{Command, Stdio};
        if command.is_empty() {
            return Err(std::io::Error::new(
                std::io::ErrorKind::InvalidInput,
                "audio sink command is empty",
            ));
        }
        let mut child = Command::new(&command[0])
            .args(&command[1..])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()?;
        let stdin = child.stdin.take();
        Ok(CommandAudioSink {
            command,
            child: Some(child),
            stdin,
            blocks: 0,
            frames: 0,
            failures: 0,
        })
    }

    /// The command line the sink was built from.
    pub fn label(&self) -> String {
        self.command.join(" ")
    }

    pub fn blocks(&self) -> usize {
        self.blocks
    }

    pub fn total_frames(&self) -> usize {
        self.frames
    }

    pub fn failures(&self) -> usize {
        self.failures
    }

    /// The player is still taking samples.
    pub fn is_live(&self) -> bool {
        self.stdin.is_some()
    }

    fn stop(&mut self) {
        self.stdin = None;
        if let Some(mut child) = self.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

impl AudioSink for CommandAudioSink {
    fn write(&mut self, block: &RenderedAudio) {
        use std::io::Write as _;
        let Some(stdin) = self.stdin.as_mut() else {
            self.failures += 1;
            return;
        };
        let bytes = pcm_f32le_bytes(block);
        if stdin.write_all(&bytes).and_then(|_| stdin.flush()).is_err() {
            self.failures += 1;
            self.stop();
            return;
        }
        let channels = block.channels.max(1) as usize;
        self.blocks += 1;
        self.frames += block.samples.len() / channels;
    }
}

impl Drop for CommandAudioSink {
    fn drop(&mut self) {
        self.stop();
    }
}

#[derive(Debug)]
struct AudioContextState {
    sample_rate: u32,
    next_id: u32,
    nodes: BTreeMap<u32, AudioNode>,
    destination: u32,
    next_buffer: u32,
    buffers: BTreeMap<u32, AudioBuffer>,
    rendered_frames: u64,
    device_blocks: usize,
    last_block: Option<RenderedAudio>,
}

/// A shareable mono WebAudio graph.
#[derive(Clone, Debug)]
pub struct AudioContext {
    inner: Arc<Mutex<AudioContextState>>,
    /// Whether a page script asked the graph to play to the device sink.
    output: Arc<std::sync::atomic::AtomicBool>,
    /// The host's player child (`CommandAudioSink`) when the host attached one.
    device: Arc<Mutex<Option<CommandAudioSink>>>,
}

impl Default for AudioContext {
    fn default() -> AudioContext {
        AudioContext::new(48_000)
    }
}

impl AudioContext {
    pub fn new(sample_rate: u32) -> AudioContext {
        let sample_rate = if sample_rate == 0 {
            48_000
        } else {
            sample_rate.min(384_000)
        };
        let mut nodes = BTreeMap::new();
        nodes.insert(
            1,
            AudioNode {
                kind: NodeKind::Destination,
                inputs: Vec::new(),
                started: true,
                start_frame: None,
                stop_frame: None,
            },
        );
        AudioContext {
            inner: Arc::new(Mutex::new(AudioContextState {
                sample_rate,
                next_id: 2,
                nodes,
                destination: 1,
                next_buffer: 1,
                buffers: BTreeMap::new(),
                rendered_frames: 0,
                device_blocks: 0,
                last_block: None,
            })),
            output: Arc::new(std::sync::atomic::AtomicBool::new(false)),
            device: Arc::new(Mutex::new(None)),
        }
    }

    fn lock(&self) -> MutexGuard<'_, AudioContextState> {
        self.inner
            .lock()
            .unwrap_or_else(|poison| poison.into_inner())
    }

    pub fn sample_rate(&self) -> u32 {
        self.lock().sample_rate
    }

    pub fn destination(&self) -> u32 {
        self.lock().destination
    }

    pub fn node_count(&self) -> usize {
        self.lock().nodes.len()
    }

    /// Monotonic render time in seconds.
    pub fn current_time(&self) -> f64 {
        let state = self.lock();
        state.rendered_frames as f64 / state.sample_rate as f64
    }

    pub fn create_oscillator(&self) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::Oscillator {
                waveform: Waveform::Sine,
                frequency: 440.0,
                frequency_automation: Automation::default(),
            },
        )
    }

    pub fn create_gain(&self) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::Gain {
                gain: 1.0,
                gain_automation: Automation::default(),
            },
        )
    }

    /// Create a biquad filter node (default lowpass, 350 Hz, Q 1).
    pub fn create_biquad_filter(&self) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::BiquadFilter {
                kind: FilterKind::Lowpass,
                frequency: 350.0,
                q: 1.0,
                filter_state: RefCell::new(BiquadState::new()),
            },
        )
    }

    /// Create a delay node with a bounded maximum delay in seconds.
    pub fn create_delay(&self, max_delay_seconds: f64) -> u32 {
        let max_seconds = if max_delay_seconds.is_finite() {
            max_delay_seconds.clamp(0.001, 2.0)
        } else {
            1.0
        };
        let mut state = self.lock();
        let frames = (max_seconds * state.sample_rate as f64).ceil() as usize + 2;
        allocate(
            &mut state,
            NodeKind::Delay {
                delay_seconds: 0.0,
                max_seconds,
                delay_state: RefCell::new(DelayState::new(frames)),
            },
        )
    }

    /// Create a zero-filled client audio buffer (`createBuffer`).
    pub fn create_buffer(
        &self,
        channels: u16,
        frames: usize,
        sample_rate: u32,
    ) -> Result<u32, AudioError> {
        if channels == 0 || channels > 8 {
            return Err(AudioError::InvalidBuffer(
                "channels must be 1..=8".to_string(),
            ));
        }
        if frames == 0 || frames > MAX_AUDIO_BUFFER_FRAMES {
            return Err(AudioError::InvalidBuffer(format!(
                "frames must be 1..={MAX_AUDIO_BUFFER_FRAMES}"
            )));
        }
        if sample_rate == 0 || sample_rate > 384_000 {
            return Err(AudioError::InvalidBuffer(
                "sampleRate must be 1..=384000".to_string(),
            ));
        }
        let mut state = self.lock();
        let id = state.next_buffer.max(1);
        state.next_buffer = id.wrapping_add(1).max(1);
        state.buffers.insert(
            id,
            AudioBuffer {
                channels,
                frames,
                sample_rate,
                samples: vec![0.0; channels as usize * frames],
            },
        );
        Ok(id)
    }

    pub fn buffer(&self, id: u32) -> Option<AudioBuffer> {
        self.lock().buffers.get(&id).cloned()
    }

    /// Write interleaved samples starting at `offset` (sample index).
    pub fn write_buffer(&self, id: u32, offset: usize, samples: &[f32]) -> bool {
        let mut state = self.lock();
        let Some(buffer) = state.buffers.get_mut(&id) else {
            return false;
        };
        let Some(end) = offset.checked_add(samples.len()) else {
            return false;
        };
        if end > buffer.samples.len() {
            return false;
        }
        buffer.samples[offset..end].copy_from_slice(samples);
        true
    }

    /// Write one channel's samples starting at a frame offset (`copyFromChannel`
    /// / `getChannelData` seam).
    pub fn write_buffer_channel(
        &self,
        id: u32,
        channel: u16,
        offset_frames: usize,
        samples: &[f32],
    ) -> bool {
        let mut state = self.lock();
        let Some(buffer) = state.buffers.get_mut(&id) else {
            return false;
        };
        if channel >= buffer.channels {
            return false;
        }
        let Some(end_frame) = offset_frames.checked_add(samples.len()) else {
            return false;
        };
        if end_frame > buffer.frames {
            return false;
        }
        let channels = buffer.channels as usize;
        for (index, sample) in samples.iter().enumerate() {
            let slot = (offset_frames + index) * channels + channel as usize;
            buffer.samples[slot] = *sample;
        }
        true
    }

    pub fn create_buffer_source(&self) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::BufferSource {
                buffer: None,
                loop_playback: false,
                offset_seconds: 0.0,
                playback_rate: 1.0,
            },
        )
    }

    pub fn set_buffer_source_buffer(&self, id: u32, buffer: u32) -> bool {
        let mut state = self.lock();
        if !state.buffers.contains_key(&buffer) {
            return false;
        }
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::BufferSource { buffer: current, .. } => {
                    *current = Some(buffer);
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn set_buffer_source_loop(&self, id: u32, loop_playback: bool) -> bool {
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::BufferSource { loop_playback: current, .. } => {
                    *current = loop_playback;
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn set_buffer_source_offset(&self, id: u32, seconds: f64) -> bool {
        if !seconds.is_finite() || seconds < 0.0 {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::BufferSource { offset_seconds, .. } => {
                    *offset_seconds = seconds;
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn set_buffer_source_playback_rate(&self, id: u32, rate: f64) -> bool {
        if !rate.is_finite() || rate < 0.0 {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::BufferSource { playback_rate, .. } => {
                    *playback_rate = rate.clamp(0.0, 16.0);
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    /// Start a buffer source at `offset_seconds` into its buffer.
    pub fn start_buffer_source(&self, id: u32, offset_seconds: f64) -> bool {
        if !self.set_buffer_source_offset(id, offset_seconds) {
            return false;
        }
        self.start(id)
    }

    pub fn create_analyser(&self) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::Analyser {
                analyser_state: RefCell::new(AnalyserState::new()),
            },
        )
    }

    pub fn set_analyser_fft_size(&self, id: u32, fft_size: usize) -> bool {
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::Analyser { analyser_state } => {
                    analyser_state.borrow_mut().set_fft_size(fft_size)
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn analyser_fft_size(&self, id: u32) -> Option<usize> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::Analyser { analyser_state } => {
                Some(analyser_state.borrow().fft_size)
            }
            _ => None,
        }
    }

    pub fn set_analyser_smoothing(&self, id: u32, smoothing: f64) -> bool {
        if !smoothing.is_finite() {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::Analyser { analyser_state } => {
                    analyser_state.borrow_mut().smoothing = smoothing.clamp(0.0, 1.0);
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn analyser_smoothing(&self, id: u32) -> Option<f64> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::Analyser { analyser_state } => {
                Some(analyser_state.borrow().smoothing)
            }
            _ => None,
        }
    }

    pub fn analyser_time_domain_data(&self, id: u32) -> Option<Vec<f32>> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::Analyser { analyser_state } => {
                Some(analyser_state.borrow().time_domain())
            }
            _ => None,
        }
    }

    pub fn analyser_frequency_data(&self, id: u32) -> Option<Vec<f32>> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::Analyser { analyser_state } => {
                Some(analyser_state.borrow_mut().frequency())
            }
            _ => None,
        }
    }

    pub fn create_wave_shaper(&self) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::WaveShaper { curve: Vec::new() },
        )
    }

    /// Create a stereo panner node (default pan 0.0, centre).
    pub fn create_stereo_panner(&self) -> u32 {
        allocate(&mut self.lock(), NodeKind::StereoPanner { pan: 0.0 })
    }

    /// Set the panner position, clamped to -1.0..=1.0 (left..right).
    pub fn set_pan(&self, id: u32, pan: f64) -> bool {
        if !pan.is_finite() {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::StereoPanner { pan: current } => {
                    *current = pan.clamp(-1.0, 1.0);
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn pan(&self, id: u32) -> Option<f64> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::StereoPanner { pan } => Some(*pan),
            _ => None,
        }
    }

    pub fn create_dynamics_compressor(&self) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::DynamicsCompressor {
                threshold_db: -24.0,
                knee_db: 30.0,
                ratio: 12.0,
                attack_s: 0.003,
                release_s: 0.25,
                compressor_state: RefCell::new(CompressorState::new()),
            },
        )
    }

    fn set_compressor_param(&self, id: u32, name: &str, value: f64) -> bool {
        if !value.is_finite() {
            return false;
        }
        let mut state = self.lock();
        let Some(node) = state.nodes.get_mut(&id) else {
            return false;
        };
        match &mut node.kind {
            NodeKind::DynamicsCompressor {
                threshold_db,
                knee_db,
                ratio,
                attack_s,
                release_s,
                ..
            } => match name {
                "threshold" => {
                    *threshold_db = value.clamp(-100.0, 0.0);
                    true
                }
                "knee" => {
                    *knee_db = value.clamp(0.0, 40.0);
                    true
                }
                "ratio" => {
                    *ratio = value.clamp(1.0, 20.0);
                    true
                }
                "attack" => {
                    *attack_s = value.clamp(0.0, 1.0);
                    true
                }
                "release" => {
                    *release_s = value.clamp(0.0, 1.0);
                    true
                }
                _ => false,
            },
            _ => false,
        }
    }

    pub fn compressor_param(&self, id: u32, name: &str) -> Option<f64> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::DynamicsCompressor {
                threshold_db,
                knee_db,
                ratio,
                attack_s,
                release_s,
                ..
            } => match name {
                "threshold" => Some(*threshold_db),
                "knee" => Some(*knee_db),
                "ratio" => Some(*ratio),
                "attack" => Some(*attack_s),
                "release" => Some(*release_s),
                _ => None,
            },
            _ => None,
        }
    }

    pub fn set_compressor_threshold(&self, id: u32, value: f64) -> bool {
        self.set_compressor_param(id, "threshold", value)
    }

    pub fn set_compressor_knee(&self, id: u32, value: f64) -> bool {
        self.set_compressor_param(id, "knee", value)
    }

    pub fn set_compressor_ratio(&self, id: u32, value: f64) -> bool {
        self.set_compressor_param(id, "ratio", value)
    }

    pub fn set_compressor_attack(&self, id: u32, value: f64) -> bool {
        self.set_compressor_param(id, "attack", value)
    }

    pub fn set_compressor_release(&self, id: u32, value: f64) -> bool {
        self.set_compressor_param(id, "release", value)
    }

    pub fn create_convolver(&self) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::Convolver {
                buffer: None,
                normalize: true,
                history: RefCell::new(Vec::new()),
            },
        )
    }

    pub fn set_convolver_buffer(&self, id: u32, buffer: u32) -> bool {
        let mut state = self.lock();
        if !state.buffers.contains_key(&buffer) {
            return false;
        }
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::Convolver { buffer: slot, .. } => {
                    *slot = Some(buffer);
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn convolver_buffer(&self, id: u32) -> Option<u32> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::Convolver { buffer, .. } => *buffer,
            _ => None,
        }
    }

    pub fn create_channel_merger(&self, channels: u16) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::ChannelMerger {
                channels: channels.clamp(1, 32),
            },
        )
    }

    pub fn create_channel_splitter(&self, channels: u16) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::ChannelSplitter {
                channels: channels.clamp(1, 32),
            },
        )
    }

    pub fn channel_count(&self, id: u32) -> Option<u16> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::ChannelMerger { channels } | NodeKind::ChannelSplitter { channels } => {
                Some(*channels)
            }
            _ => None,
        }
    }

    pub fn create_panner(&self) -> u32 {
        allocate(
            &mut self.lock(),
            NodeKind::Panner {
                x: 0.0,
                y: 0.0,
                z: 0.0,
            },
        )
    }

    pub fn set_panner_position(&self, id: u32, x: f64, y: f64, z: f64) -> bool {
        if !x.is_finite() || !y.is_finite() || !z.is_finite() {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::Panner {
                    x: sx,
                    y: sy,
                    z: sz,
                } => {
                    *sx = x;
                    *sy = y;
                    *sz = z;
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn panner_position(&self, id: u32) -> Option<(f64, f64, f64)> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::Panner { x, y, z } => Some((*x, *y, *z)),
            _ => None,
        }
    }

    pub fn set_wave_shaper_curve(&self, id: u32, curve: &[f32]) -> bool {
        if curve.is_empty() || curve.len() > 4096 || !curve.iter().all(|value| value.is_finite()) {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::WaveShaper { curve: current } => {
                    *current = curve.to_vec();
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn wave_shaper_curve(&self, id: u32) -> Option<Vec<f32>> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::WaveShaper { curve } => Some(curve.clone()),
            _ => None,
        }
    }

    fn schedule(&self, id: u32, event: AutomationEvent) -> bool {
        if !event.time().is_finite() || event.time() < 0.0 {
            return false;
        }
        let mut state = self.lock();
        let Some(node) = state.nodes.get_mut(&id) else {
            return false;
        };
        let Some(automation) = node_automation_mut(node) else {
            return false;
        };
        automation.insert(event);
        true
    }

    /// Schedule an instantaneous value change at `time` (seconds).
    pub fn set_value_at_time(&self, id: u32, value: f64, time: f64) -> bool {
        value.is_finite()
            && self.schedule(id, AutomationEvent::SetValueAtTime { value, time })
    }

    /// Linearly ramp the parameter to `value` at `time`.
    pub fn linear_ramp_to_value_at_time(&self, id: u32, value: f64, time: f64) -> bool {
        value.is_finite()
            && self.schedule(id, AutomationEvent::LinearRampToValueAtTime { value, time })
    }

    /// Exponentially ramp the parameter to `value` at `time`.
    pub fn exponential_ramp_to_value_at_time(&self, id: u32, value: f64, time: f64) -> bool {
        value.is_finite()
            && self.schedule(id, AutomationEvent::ExponentialRampToValueAtTime { value, time })
    }

    /// Approach `target` exponentially from `time` with `time_constant`.
    pub fn set_target_at_time(&self, id: u32, target: f64, time: f64, time_constant: f64) -> bool {
        target.is_finite()
            && time_constant.is_finite()
            && time_constant >= 0.0
            && self.schedule(id, AutomationEvent::SetTargetAtTime { target, time, time_constant })
    }

    /// Remove scheduled events at or after `time`.
    pub fn cancel_scheduled_values(&self, id: u32, time: f64) -> bool {
        if !time.is_finite() || time < 0.0 {
            return false;
        }
        let mut state = self.lock();
        let Some(node) = state.nodes.get_mut(&id) else {
            return false;
        };
        let Some(automation) = node_automation_mut(node) else {
            return false;
        };
        automation.cancel_from(time);
        true
    }

    /// The parameter's automated value at `time` (seconds), clamped to its range.
    pub fn parameter_value_at(&self, id: u32, time: f64) -> Option<f64> {
        if !time.is_finite() || time < 0.0 {
            return None;
        }
        let state = self.lock();
        let node = state.nodes.get(&id)?;
        Some(match &node.kind {
            NodeKind::Oscillator { frequency, frequency_automation, .. } => {
                frequency_automation.value_at(*frequency, time).clamp(0.0, 20_000.0)
            }
            NodeKind::Gain { gain, gain_automation } => {
                gain_automation.value_at(*gain, time).clamp(-100.0, 100.0)
            }
            NodeKind::BiquadFilter { .. }
            | NodeKind::Delay { .. }
            | NodeKind::BufferSource { .. }
            | NodeKind::Analyser { .. }
            | NodeKind::WaveShaper { .. }
            | NodeKind::StereoPanner { .. }
            | NodeKind::DynamicsCompressor { .. }
            | NodeKind::Convolver { .. }
            | NodeKind::ChannelMerger { .. }
            | NodeKind::ChannelSplitter { .. }
            | NodeKind::Panner { .. }
            | NodeKind::Destination => return None,
        })
    }

    pub fn set_waveform(&self, id: u32, waveform: Waveform) -> bool {
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::Oscillator {
                    waveform: current, ..
                } => {
                    *current = waveform;
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn set_frequency(&self, id: u32, frequency: f64) -> bool {
        if !frequency.is_finite() {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::Oscillator {
                    frequency: current, ..
                } => {
                    *current = frequency.clamp(0.0, 20_000.0);
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn set_gain(&self, id: u32, gain: f64) -> bool {
        if !gain.is_finite() {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::Gain { gain: current, .. } => {
                    *current = gain.clamp(-100.0, 100.0);
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn set_filter_type(&self, id: u32, name: &str) -> bool {
        let Some(kind) = FilterKind::parse(name) else {
            return false;
        };
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::BiquadFilter { kind: current, .. } => {
                    *current = kind;
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn filter_type(&self, id: u32) -> Option<FilterKind> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::BiquadFilter { kind, .. } => Some(*kind),
            _ => None,
        }
    }

    pub fn set_filter_frequency(&self, id: u32, frequency: f64) -> bool {
        if !frequency.is_finite() {
            return false;
        }
        let mut state = self.lock();
        let nyquist = state.sample_rate.max(1) as f64 / 2.0;
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::BiquadFilter { frequency: current, .. } => {
                    *current = frequency.clamp(10.0, (nyquist - 1.0).max(10.0));
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn filter_frequency(&self, id: u32) -> Option<f64> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::BiquadFilter { frequency, .. } => Some(*frequency),
            _ => None,
        }
    }

    pub fn set_filter_q(&self, id: u32, q: f64) -> bool {
        if !q.is_finite() {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::BiquadFilter { q: current, .. } => {
                    *current = q.clamp(0.0001, 1000.0);
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn set_delay_time(&self, id: u32, seconds: f64) -> bool {
        if !seconds.is_finite() {
            return false;
        }
        let mut state = self.lock();
        match state.nodes.get_mut(&id) {
            Some(node) => match &mut node.kind {
                NodeKind::Delay { delay_seconds, max_seconds, .. } => {
                    *delay_seconds = seconds.clamp(0.0, *max_seconds);
                    true
                }
                _ => false,
            },
            None => false,
        }
    }

    pub fn delay_time(&self, id: u32) -> Option<f64> {
        let state = self.lock();
        match &state.nodes.get(&id)?.kind {
            NodeKind::Delay { delay_seconds, .. } => Some(*delay_seconds),
            _ => None,
        }
    }

    pub fn connect(&self, from: u32, to: u32) -> Result<(), AudioError> {
        let mut state = self.lock();
        if !state.nodes.contains_key(&from) {
            return Err(AudioError::UnknownNode(from));
        }
        if !state.nodes.contains_key(&to) {
            return Err(AudioError::UnknownNode(to));
        }
        if from == to {
            return Err(AudioError::InvalidConnection(
                "a node cannot connect to itself".to_string(),
            ));
        }
        if matches!(
            state.nodes.get(&from).map(|node| &node.kind),
            Some(NodeKind::Destination)
        ) {
            return Err(AudioError::InvalidConnection(
                "the destination has no output".to_string(),
            ));
        }
        if matches!(
            state.nodes.get(&to).map(|node| &node.kind),
            Some(NodeKind::Oscillator { .. } | NodeKind::BufferSource { .. })
        ) {
            return Err(AudioError::InvalidConnection(
                "a source node has no input".to_string(),
            ));
        }
        if has_upstream(&state, from, to) {
            return Err(AudioError::InvalidConnection(
                "the connection would create a cycle".to_string(),
            ));
        }
        let node = state.nodes.get_mut(&to).expect("checked above");
        if node.inputs.contains(&from) {
            return Err(AudioError::InvalidConnection(
                "the nodes are already connected".to_string(),
            ));
        }
        node.inputs.push(from);
        Ok(())
    }

    pub fn disconnect(&self, from: u32, to: u32) -> bool {
        let mut state = self.lock();
        let Some(node) = state.nodes.get_mut(&to) else {
            return false;
        };
        let Some(index) = node.inputs.iter().position(|input| *input == from) else {
            return false;
        };
        node.inputs.remove(index);
        true
    }

    pub fn start(&self, id: u32) -> bool {
        let mut state = self.lock();
        let rendered_frames = state.rendered_frames;
        let Some(node) = state.nodes.get_mut(&id) else {
            return false;
        };
        if matches!(&node.kind, NodeKind::Destination) {
            return false;
        }
        node.started = true;
        node.start_frame = Some(rendered_frames);
        node.stop_frame = None;
        true
    }

    pub fn stop(&self, id: u32) -> bool {
        let mut state = self.lock();
        let rendered_frames = state.rendered_frames;
        let Some(node) = state.nodes.get_mut(&id) else {
            return false;
        };
        if !node.started || node.stop_frame.is_some() {
            return false;
        }
        node.stop_frame = Some(rendered_frames);
        true
    }

    /// Render the next `frames` mono samples from the destination.
    pub fn render(&self, frames: usize) -> Vec<f32> {
        let frames = frames.min(1_000_000);
        let mut state = self.lock();
        let mut out = Vec::with_capacity(frames);
        for _ in 0..frames {
            let sample_index = state.rendered_frames;
            let mut visiting = Vec::new();
            let value = sample_node(&state, state.destination, sample_index, &mut visiting);
            out.push(value as f32);
            state.rendered_frames += 1;
        }
        out
    }

    pub fn channels(&self) -> u16 {
        2
    }

    /// Render `frames` frames as interleaved stereo (left, right).
    ///
    /// A stereo-aware pass carries left/right channels through the graph so
    /// `StereoPannerNode`/`PannerNode` gains and channel nodes shape the mix.
    pub fn render_stereo(&self, frames: usize) -> Vec<f32> {
        let frames = frames.min(1_000_000);
        let mut state = self.lock();
        let mut out = Vec::with_capacity(frames * 2);
        for _ in 0..frames {
            let sample_index = state.rendered_frames;
            let mut visiting = Vec::new();
            let (left, right) =
                sample_node_stereo(&state, state.destination, sample_index, &mut visiting);
            out.push(left as f32);
            out.push(right as f32);
            state.rendered_frames += 1;
        }
        out
    }

    /// Render stereo audio and hand the block to the host device sink.
    pub fn render_to_sink(
        &self,
        frames: usize,
        sink: &mut dyn AudioSink,
    ) -> RenderedAudio {
        let block = RenderedAudio {
            sample_rate: self.sample_rate(),
            channels: self.channels(),
            samples: self.render_stereo(frames),
        };
        {
            let mut state = self.lock();
            state.device_blocks += 1;
            state.last_block = Some(block.clone());
        }
        sink.write(&block);
        block
    }

    /// Render through a recording sink and keep the last block.
    pub fn present(&self, frames: usize) -> RenderedAudio {
        let mut sink = RecordingAudioSink::new();
        self.render_to_sink(frames, &mut sink)
    }

    pub fn rendered_blocks(&self) -> usize {
        self.lock().device_blocks
    }

    pub fn last_block(&self) -> Option<RenderedAudio> {
        self.lock().last_block.clone()
    }

    /// Attach the host's device sink (a player child) to this graph.
    pub fn attach_device_sink(&self, sink: CommandAudioSink) {
        let mut device = self
            .device
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        *device = Some(sink);
    }

    /// True when a live player child is attached.
    pub fn has_device_sink(&self) -> bool {
        let device = self
            .device
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        device.as_ref().map(|sink| sink.is_live()).unwrap_or(false)
    }

    /// Start pumping the graph to the attached device sink; true when audible.
    pub fn start_output(&self) -> bool {
        if !self.has_device_sink() {
            return false;
        }
        self.output
            .store(true, std::sync::atomic::Ordering::SeqCst);
        true
    }

    pub fn stop_output(&self) {
        self.output
            .store(false, std::sync::atomic::Ordering::SeqCst);
    }

    pub fn output_running(&self) -> bool {
        self.output.load(std::sync::atomic::Ordering::SeqCst)
    }

    /// Render one block into the attached device sink. A dead player turns
    /// output off so the host loop stops spinning on a broken pipe.
    pub fn pump_output(&self, frames: usize) -> Option<RenderedAudio> {
        if frames == 0 || !self.output_running() {
            return None;
        }
        let mut device = self
            .device
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        let sink = device.as_mut()?;
        if !sink.is_live() {
            self.stop_output();
            return None;
        }
        let block = self.render_to_sink(frames, sink);
        if !sink.is_live() {
            self.stop_output();
        }
        Some(block)
    }

    /// Blocks and frames the attached player child has taken (diagnostics).
    pub fn device_sink_progress(&self) -> (usize, usize) {
        let device = self
            .device
            .lock()
            .unwrap_or_else(|poison| poison.into_inner());
        device
            .as_ref()
            .map(|sink| (sink.blocks(), sink.total_frames()))
            .unwrap_or((0, 0))
    }

    /// Register the `__jawn_audio_*` host functions and evaluate
    /// `JAWNOS_WEB_AUDIO_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_sample_rate",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.sample_rate() as f64)))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_destination",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.destination() as f64)))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_oscillator",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.create_oscillator() as f64)))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_gain",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.create_gain() as f64)))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_filter",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.create_biquad_filter() as f64)))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_filter_type",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let name = string_arg(args.get(1), "audio filter type")?;
                Ok(JsValue::Bool(ctx.set_filter_type(id, &name)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_filter_frequency",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let frequency = number_arg(args.get(1), "audio filter frequency")?;
                Ok(JsValue::Bool(ctx.set_filter_frequency(id, frequency)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_filter_q",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let q = number_arg(args.get(1), "audio filter Q")?;
                Ok(JsValue::Bool(ctx.set_filter_q(id, q)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_delay",
            crate::hardening::guard_host(Box::new(move |args| {
                let max_delay = args
                    .first()
                    .and_then(JsValue::as_f64)
                    .unwrap_or(1.0);
                Ok(JsValue::Number(ctx.create_delay(max_delay) as f64))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_delay_time",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let seconds = number_arg(args.get(1), "audio delay time")?;
                Ok(JsValue::Bool(ctx.set_delay_time(id, seconds)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_stereo_panner",
            crate::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::Number(ctx.create_stereo_panner() as f64))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_pan",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let pan = number_arg(args.get(1), "audio pan")?;
                Ok(JsValue::Bool(ctx.set_pan(id, pan)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_buffer",
            crate::hardening::guard_host(Box::new(move |args| {
                let channels = u32_arg(args.first(), "audio buffer channels")? as u16;
                let frames = u32_arg(args.get(1), "audio buffer frames")? as usize;
                let sample_rate = u32_arg(args.get(2), "audio buffer sample rate")?;
                let id = ctx
                    .create_buffer(channels, frames, sample_rate)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Number(id as f64))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_write_buffer",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let offset = u32_arg(args.get(1), "audio buffer offset")? as usize;
                let text = string_arg(args.get(2), "audio buffer samples")?;
                let samples = parse_sample_list(&text)?;
                Ok(JsValue::Bool(ctx.write_buffer(id, offset, &samples)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_write_channel",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let channel = u32_arg(args.get(1), "audio buffer channel")? as u16;
                let offset = u32_arg(args.get(2), "audio buffer frame offset")? as usize;
                let text = string_arg(args.get(3), "audio channel samples")?;
                let samples = parse_sample_list(&text)?;
                Ok(JsValue::Bool(
                    ctx.write_buffer_channel(id, channel, offset, &samples)
                ))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_buffer_info",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = ctx
                    .buffer(id)
                    .ok_or_else(|| JsError::new(format!("unknown audio buffer {id}")))?;
                Ok(JsValue::String(format!(
                    "{{\"channels\":{},\"frames\":{},\"sampleRate\":{}}}",
                    buffer.channels, buffer.frames, buffer.sample_rate
                )))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_buffer_source",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.create_buffer_source() as f64)))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_buffer_source_set_buffer",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = id_arg(args.get(1))?;
                Ok(JsValue::Bool(ctx.set_buffer_source_buffer(id, buffer)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_buffer_source_loop",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let loop_playback = args.get(1).and_then(JsValue::as_bool).unwrap_or(false);
                Ok(JsValue::Bool(ctx.set_buffer_source_loop(id, loop_playback)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_buffer_source_offset",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let seconds = number_arg(args.get(1), "audio source offset")?;
                Ok(JsValue::Bool(ctx.set_buffer_source_offset(id, seconds)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_buffer_source_rate",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let rate = number_arg(args.get(1), "audio source rate")?;
                Ok(JsValue::Bool(ctx.set_buffer_source_playback_rate(id, rate)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_analyser",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.create_analyser() as f64)))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_analyser_fft_size",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let size = number_arg(args.get(1), "analyser fft size")?;
                if size < 0.0 || size.fract() != 0.0 || size > 32_768.0 {
                    return Ok(JsValue::Bool(false));
                }
                Ok(JsValue::Bool(ctx.set_analyser_fft_size(id, size as usize)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_analyser_fft_size",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                match ctx.analyser_fft_size(id) {
                    Some(size) => Ok(JsValue::Number(size as f64)),
                    None => Ok(JsValue::Null),
                }
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_analyser_smoothing",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let smoothing = number_arg(args.get(1), "analyser smoothing")?;
                Ok(JsValue::Bool(ctx.set_analyser_smoothing(id, smoothing)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_analyser_smoothing",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                match ctx.analyser_smoothing(id) {
                    Some(smoothing) => Ok(JsValue::Number(smoothing)),
                    None => Ok(JsValue::Null),
                }
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_analyser_time_domain",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                match ctx.analyser_time_domain_data(id) {
                    Some(samples) => Ok(JsValue::String(samples_json(&samples))),
                    None => Ok(JsValue::Null),
                }
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_analyser_frequency",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                match ctx.analyser_frequency_data(id) {
                    Some(bins) => Ok(JsValue::String(samples_json(&bins))),
                    None => Ok(JsValue::Null),
                }
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_wave_shaper",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.create_wave_shaper() as f64)))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_wave_shaper_set_curve",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let text = string_arg(args.get(1), "wave shaper curve")?;
                let curve = parse_sample_list(&text)?;
                Ok(JsValue::Bool(ctx.set_wave_shaper_curve(id, &curve)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_wave_shaper_curve",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                match ctx.wave_shaper_curve(id) {
                    Some(curve) => Ok(JsValue::String(samples_json(&curve))),
                    None => Ok(JsValue::Null),
                }
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_gain",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let gain = number_arg(args.get(1), "audio gain")?;
                Ok(JsValue::Bool(ctx.set_gain(id, gain)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_frequency",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let frequency = number_arg(args.get(1), "audio frequency")?;
                Ok(JsValue::Bool(ctx.set_frequency(id, frequency)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_waveform",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let name = string_arg(args.get(1), "audio waveform")?;
                let waveform = Waveform::parse(&name)
                    .ok_or_else(|| JsError::new(format!("unknown audio waveform {name:?}")))?;
                Ok(JsValue::Bool(ctx.set_waveform(id, waveform)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_connect",
            crate::hardening::guard_host(Box::new(move |args| {
                let from = id_arg(args.first())?;
                let to = id_arg(args.get(1))?;
                ctx.connect(from, to)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_disconnect",
            crate::hardening::guard_host(Box::new(move |args| {
                let from = id_arg(args.first())?;
                let to = id_arg(args.get(1))?;
                Ok(JsValue::Bool(ctx.disconnect(from, to)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_start",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(ctx.start(id)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_stop",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(ctx.stop(id)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_render",
            crate::hardening::guard_host(Box::new(move |args| {
                let frames = number_arg(args.first(), "audio render frames")?;
                if frames < 0.0 {
                    return Err(JsError::new("audio render frames must be non-negative"));
                }
                let samples = ctx.render(frames as usize);
                let text: Vec<String> =
                    samples.iter().map(|sample| format!("{sample:.6}")).collect();
                Ok(JsValue::String(format!("[{}]", text.join(","))))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_channels",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.channels() as f64)))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_render_stereo",
            crate::hardening::guard_host(Box::new(move |args| {
                let frames = number_arg(args.first(), "audio render frames")?;
                if frames < 0.0 {
                    return Err(JsError::new("audio render frames must be non-negative"));
                }
                let samples = ctx.render_stereo(frames as usize);
                Ok(JsValue::String(samples_json(&samples)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_present",
            crate::hardening::guard_host(Box::new(move |args| {
                let frames = number_arg(args.first(), "audio present frames")?;
                if frames < 0.0 {
                    return Err(JsError::new("audio present frames must be non-negative"));
                }
                let block = ctx.present(frames as usize);
                Ok(JsValue::String(format!(
                    "{{\"sampleRate\":{},\"channels\":{},\"samples\":{}}}",
                    block.sample_rate,
                    block.channels,
                    samples_json(&block.samples)
                )))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_output_start",
            crate::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::Bool(ctx.start_output()))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_output_stop",
            crate::hardening::guard_host(Box::new(move |_args| {
                ctx.stop_output();
                Ok(JsValue::Bool(true))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_output_available",
            crate::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::Bool(ctx.has_device_sink()))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_current_time",
            crate::hardening::guard_host(Box::new(move |_args| Ok(JsValue::Number(ctx.current_time())))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_value_at_time",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = number_arg(args.get(1), "audio parameter value")?;
                let time = number_arg(args.get(2), "audio parameter time")?;
                Ok(JsValue::Bool(ctx.set_value_at_time(id, value, time)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_linear_ramp",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = number_arg(args.get(1), "audio parameter value")?;
                let time = number_arg(args.get(2), "audio parameter time")?;
                Ok(JsValue::Bool(ctx.linear_ramp_to_value_at_time(id, value, time)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_exponential_ramp",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let value = number_arg(args.get(1), "audio parameter value")?;
                let time = number_arg(args.get(2), "audio parameter time")?;
                Ok(JsValue::Bool(ctx.exponential_ramp_to_value_at_time(id, value, time)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_target_at_time",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let target = number_arg(args.get(1), "audio parameter target")?;
                let time = number_arg(args.get(2), "audio parameter time")?;
                let time_constant = number_arg(args.get(3), "audio time constant")?;
                Ok(JsValue::Bool(ctx.set_target_at_time(id, target, time, time_constant)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_cancel_scheduled",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let time = number_arg(args.get(1), "audio parameter time")?;
                Ok(JsValue::Bool(ctx.cancel_scheduled_values(id, time)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_param_value_at",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let time = number_arg(args.get(1), "audio parameter time")?;
                Ok(match ctx.parameter_value_at(id, time) {
                    Some(value) => JsValue::Number(value),
                    None => JsValue::Null,
                })
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_compressor",
            crate::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::Number(ctx.create_dynamics_compressor() as f64))
            })),
        )?;
        for (host, name) in [
            ("__jawn_audio_compressor_threshold", "threshold"),
            ("__jawn_audio_compressor_knee", "knee"),
            ("__jawn_audio_compressor_ratio", "ratio"),
            ("__jawn_audio_compressor_attack", "attack"),
            ("__jawn_audio_compressor_release", "release"),
        ] {
            let ctx = self.clone();
            let param = name.to_string();
            runtime.define_host_function(
                host,
                crate::hardening::guard_host(Box::new(move |args| {
                    let id = id_arg(args.first())?;
                    let value = number_arg(args.get(1), "audio compressor parameter")?;
                    Ok(JsValue::Bool(ctx.set_compressor_param(id, &param, value)))
                })),
            )?;
        }
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_convolver",
            crate::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::Number(ctx.create_convolver() as f64))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_convolver_buffer",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let buffer = id_arg(args.get(1))?;
                Ok(JsValue::Bool(ctx.set_convolver_buffer(id, buffer)))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_channel_merger",
            crate::hardening::guard_host(Box::new(move |args| {
                let channels = args
                    .first()
                    .and_then(JsValue::as_f64)
                    .filter(|value| value.is_finite() && *value >= 0.0)
                    .unwrap_or(2.0) as u16;
                Ok(JsValue::Number(ctx.create_channel_merger(channels) as f64))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_channel_splitter",
            crate::hardening::guard_host(Box::new(move |args| {
                let channels = args
                    .first()
                    .and_then(JsValue::as_f64)
                    .filter(|value| value.is_finite() && *value >= 0.0)
                    .unwrap_or(2.0) as u16;
                Ok(JsValue::Number(ctx.create_channel_splitter(channels) as f64))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_panner",
            crate::hardening::guard_host(Box::new(move |_args| {
                Ok(JsValue::Number(ctx.create_panner() as f64))
            })),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_panner_position",
            crate::hardening::guard_host(Box::new(move |args| {
                let id = id_arg(args.first())?;
                let x = number_arg(args.get(1), "panner x")?;
                let y = number_arg(args.get(2), "panner y")?;
                let z = number_arg(args.get(3), "panner z")?;
                Ok(JsValue::Bool(ctx.set_panner_position(id, x, y, z)))
            })),
        )?;
        runtime.eval(JAWNOS_WEB_AUDIO_SHIM_JS)?;
        Ok(())
    }
}

fn allocate(state: &mut AudioContextState, kind: NodeKind) -> u32 {
    let id = state.next_id;
    state.next_id = state.next_id.wrapping_add(1).max(2);
    state.nodes.insert(
        id,
        AudioNode {
            kind,
            inputs: Vec::new(),
            started: false,
            start_frame: None,
            stop_frame: None,
        },
    );
    id
}

fn sample_node(
    state: &AudioContextState,
    id: u32,
    sample_index: u64,
    visiting: &mut Vec<u32>,
) -> f64 {
    if visiting.contains(&id) {
        return 0.0;
    }
    let Some(node) = state.nodes.get(&id) else {
        return 0.0;
    };
    match &node.kind {
        NodeKind::Oscillator {
            waveform,
            frequency,
            frequency_automation,
        } => {
            if !node.started {
                return 0.0;
            }
            if let Some(stop) = node.stop_frame {
                if sample_index >= stop {
                    return 0.0;
                }
            }
            let time = sample_index as f64 / state.sample_rate as f64;
            let frequency = frequency_automation
                .value_at(*frequency, time)
                .clamp(0.0, 20_000.0);
            let phase = (frequency * time).fract();
            waveform.sample(phase)
        }
        NodeKind::Gain {
            gain,
            gain_automation,
        } => {
            visiting.push(id);
            let sum: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            let time = sample_index as f64 / state.sample_rate as f64;
            let gain = gain_automation.value_at(*gain, time).clamp(-100.0, 100.0);
            sum * gain
        }
        NodeKind::BiquadFilter {
            kind,
            frequency,
            q,
            filter_state,
        } => {
            visiting.push(id);
            let input: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            filter_state
                .borrow_mut()
                .process(input, *kind, *frequency, *q, state.sample_rate)
        }
        NodeKind::Delay {
            delay_seconds,
            delay_state,
            ..
        } => {
            visiting.push(id);
            let input: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            delay_state
                .borrow_mut()
                .process(input, *delay_seconds, state.sample_rate)
        }
        NodeKind::BufferSource {
            buffer,
            loop_playback,
            offset_seconds,
            playback_rate,
        } => {
            if !node.started {
                return 0.0;
            }
            if let Some(stop) = node.stop_frame {
                if sample_index >= stop {
                    return 0.0;
                }
            }
            let Some(buffer_id) = buffer else {
                return 0.0;
            };
            let Some(audio_buffer) = state.buffers.get(buffer_id) else {
                return 0.0;
            };
            if audio_buffer.frames == 0 {
                return 0.0;
            }
            let start = node.start_frame.unwrap_or(0);
            if sample_index < start {
                return 0.0;
            }
            let elapsed = (sample_index - start) as f64;
            let mut position = offset_seconds * audio_buffer.sample_rate as f64
                + elapsed * playback_rate.max(0.0);
            let length = audio_buffer.frames as f64;
            if *loop_playback {
                position = position.rem_euclid(length);
            } else if position >= length || position < 0.0 {
                return 0.0;
            }
            let index = position.floor() as usize;
            let fraction = position - index as f64;
            let current = audio_buffer.mono_sample(index);
            let next_index = if *loop_playback {
                (index + 1) % audio_buffer.frames
            } else {
                (index + 1).min(audio_buffer.frames - 1)
            };
            let next = audio_buffer.mono_sample(next_index);
            current * (1.0 - fraction) + next * fraction
        }
        NodeKind::Analyser { analyser_state } => {
            visiting.push(id);
            let input: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            analyser_state.borrow_mut().push(input as f32);
            input
        }
        NodeKind::WaveShaper { curve } => {
            visiting.push(id);
            let input: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            shape_curve(curve, input)
        }
        // The mono graph sums the panner's input here; `render_stereo` uses
        // `sample_node_stereo` so the equal-power gains apply per channel.
        NodeKind::StereoPanner { .. } => {
            visiting.push(id);
            let sum: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            sum
        }
        NodeKind::DynamicsCompressor {
            threshold_db,
            knee_db,
            ratio,
            attack_s,
            release_s,
            compressor_state,
        } => {
            visiting.push(id);
            let input: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            let level_db = 20.0 * input.abs().max(1e-9).log10();
            let over = level_db - *threshold_db;
            let slope = 1.0 - 1.0 / ratio.max(1.0);
            let reduction_db = if *knee_db > 0.0 && over > -*knee_db / 2.0 && over < *knee_db / 2.0 {
                let t = over + *knee_db / 2.0;
                (t * t / (2.0 * *knee_db)) * slope
            } else if over > 0.0 {
                over * slope
            } else {
                0.0
            };
            let desired = 10f64.powf(-reduction_db / 20.0).clamp(0.0, 1.0);
            let mut env = compressor_state.borrow_mut();
            let rate = state.sample_rate as f64;
            let coeff = if desired < env.envelope {
                1.0 - (-1.0 / (attack_s.max(0.0001) * rate)).exp()
            } else {
                1.0 - (-1.0 / (release_s.max(0.0001) * rate)).exp()
            };
            env.envelope += coeff * (desired - env.envelope);
            input * env.envelope
        }
        NodeKind::Convolver {
            buffer,
            normalize,
            history,
        } => {
            visiting.push(id);
            let input: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            let mut hist = history.borrow_mut();
            hist.insert(0, input);
            let Some(buffer_id) = buffer else {
                hist.truncate(1);
                return input;
            };
            let Some(audio_buffer) = state.buffers.get(buffer_id) else {
                hist.truncate(1);
                return input;
            };
            let frames = audio_buffer.frames;
            if frames == 0 {
                return input;
            }
            hist.truncate(frames.max(1));
            let scale = if *normalize {
                let energy: f64 = (0..frames)
                    .map(|index| {
                        let sample = audio_buffer.mono_sample(index);
                        sample * sample
                    })
                    .sum();
                if energy > 0.0 {
                    1.0 / energy.sqrt()
                } else {
                    1.0
                }
            } else {
                1.0
            };
            let mut out = 0.0;
            for (k, sample) in hist.iter().enumerate() {
                if k >= frames {
                    break;
                }
                out += sample * audio_buffer.mono_sample(k) * scale;
            }
            out
        }
        NodeKind::ChannelMerger { .. } | NodeKind::ChannelSplitter { .. } => {
            visiting.push(id);
            let sum: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            sum
        }
        NodeKind::Panner { x, y, z } => {
            visiting.push(id);
            let sum: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            sum * panner_distance_gain(*x, *y, *z)
        }
        NodeKind::Destination => {
            visiting.push(id);
            let sum: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            sum
        }
    }
}

fn sum_stereo_inputs(
    state: &AudioContextState,
    inputs: &[u32],
    sample_index: u64,
    visiting: &mut Vec<u32>,
) -> (f64, f64) {
    let mut left = 0.0;
    let mut right = 0.0;
    for input in inputs {
        let (l, r) = sample_node_stereo(state, *input, sample_index, visiting);
        left += l;
        right += r;
    }
    (left, right)
}

fn sample_node_stereo(
    state: &AudioContextState,
    id: u32,
    sample_index: u64,
    visiting: &mut Vec<u32>,
) -> (f64, f64) {
    if visiting.contains(&id) {
        return (0.0, 0.0);
    }
    let Some(node) = state.nodes.get(&id) else {
        return (0.0, 0.0);
    };
    match &node.kind {
        NodeKind::Destination | NodeKind::Gain { .. } => {
            visiting.push(id);
            let (left, right) = sum_stereo_inputs(state, &node.inputs, sample_index, visiting);
            visiting.pop();
            match &node.kind {
                NodeKind::Gain {
                    gain,
                    gain_automation,
                } => {
                    let time = sample_index as f64 / state.sample_rate as f64;
                    let gain = gain_automation.value_at(*gain, time).clamp(-100.0, 100.0);
                    (left * gain, right * gain)
                }
                _ => (left, right),
            }
        }
        NodeKind::StereoPanner { pan } => {
            visiting.push(id);
            let (left, right) = sum_stereo_inputs(state, &node.inputs, sample_index, visiting);
            visiting.pop();
            let mono = (left + right) * 0.5;
            let (gl, gr) = stereo_pan_gains(*pan);
            (mono * gl, mono * gr)
        }
        NodeKind::Panner { x, y, z } => {
            visiting.push(id);
            let (left, right) = sum_stereo_inputs(state, &node.inputs, sample_index, visiting);
            visiting.pop();
            let mono = (left + right) * 0.5;
            let gain = panner_distance_gain(*x, *y, *z);
            let pan = panner_azimuth_pan(*x, *y, *z);
            let (gl, gr) = stereo_pan_gains(pan);
            (mono * gain * gl, mono * gain * gr)
        }
        NodeKind::ChannelMerger { channels } => {
            visiting.push(id);
            let mut left = 0.0;
            let mut right = 0.0;
            for (index, input) in node.inputs.iter().enumerate() {
                let (il, ir) = sample_node_stereo(state, *input, sample_index, visiting);
                let mono = (il + ir) * 0.5;
                if index == 0 {
                    left += mono;
                } else if index == 1 {
                    right += mono;
                } else if *channels > 2 {
                    if index % 2 == 0 {
                        left += mono;
                    } else {
                        right += mono;
                    }
                }
            }
            visiting.pop();
            (left, right)
        }
        NodeKind::ChannelSplitter { .. } => {
            visiting.push(id);
            let (left, right) = sum_stereo_inputs(state, &node.inputs, sample_index, visiting);
            visiting.pop();
            (left, right)
        }
        _ => {
            let mono = sample_node(state, id, sample_index, visiting);
            (mono, mono)
        }
    }
}

fn node_automation_mut(node: &mut AudioNode) -> Option<&mut Automation> {
    match &mut node.kind {
        NodeKind::Oscillator { frequency_automation, .. } => Some(frequency_automation),
        NodeKind::Gain { gain_automation, .. } => Some(gain_automation),
        NodeKind::BiquadFilter { .. }
        | NodeKind::Delay { .. }
        | NodeKind::BufferSource { .. }
        | NodeKind::Analyser { .. }
        | NodeKind::WaveShaper { .. }
        | NodeKind::StereoPanner { .. }
        | NodeKind::DynamicsCompressor { .. }
        | NodeKind::Convolver { .. }
        | NodeKind::ChannelMerger { .. }
        | NodeKind::ChannelSplitter { .. }
        | NodeKind::Panner { .. }
        | NodeKind::Destination => None,
    }
}

fn has_upstream(state: &AudioContextState, node: u32, wanted: u32) -> bool {
    let mut stack = vec![node];
    let mut seen = Vec::new();
    while let Some(current) = stack.pop() {
        if current == wanted {
            return true;
        }
        if seen.contains(&current) {
            continue;
        }
        seen.push(current);
        if let Some(node) = state.nodes.get(&current) {
            for input in &node.inputs {
                stack.push(*input);
            }
        }
    }
    false
}

/// JavaScript that exposes the host functions as a synchronous helper. The
/// real `AudioContext` shim over `jawnosWebAudio` shares the stereo/sink seam.
pub const JAWNOS_WEB_AUDIO_SHIM_JS: &str = r#"
(function () {
  function makeParam(nodeId, initial, hostSetter) {
    var current = Number(initial);
    var param = {
      setValueAtTime: function (value, time) {
        var next = Number(value);
        // Mirror the value setter: only track `current` when the host
        // accepts the value (it rejects non-finite input), otherwise
        // param.value would diverge from the audible graph.
        if (__jawn_audio_set_value_at_time(nodeId, next, Number(time) || 0) !== false) {
          current = next;
        }
      },
      linearRampToValueAtTime: function (value, time) {
        __jawn_audio_linear_ramp(nodeId, Number(value), Number(time) || 0);
      },
      exponentialRampToValueAtTime: function (value, time) {
        __jawn_audio_exponential_ramp(nodeId, Number(value), Number(time) || 0);
      },
      setTargetAtTime: function (target, time, timeConstant) {
        __jawn_audio_set_target_at_time(
          nodeId, Number(target), Number(time) || 0, Number(timeConstant) || 0
        );
      },
      cancelScheduledValues: function (time) {
        __jawn_audio_cancel_scheduled(nodeId, Number(time) || 0);
      },
      valueAtTime: function (time) {
        return __jawn_audio_param_value_at(nodeId, Number(time) || 0);
      }
    };
    Object.defineProperty(param, "value", {
      get: function () { return current; },
      set: function (value) {
        var next = Number(value);
        if (!hostSetter || hostSetter(next) !== false) { current = next; }
      },
      enumerable: true
    });
    return param;
  }
  function makeNode(id, type) {
    return {
      id: id,
      type: type,
      connect: function (target) {
        return __jawn_audio_connect(this.id, target.id === undefined ? Number(target) : target.id);
      },
      disconnect: function (target) {
        return __jawn_audio_disconnect(this.id, target.id === undefined ? Number(target) : target.id);
      },
      start: function () { return __jawn_audio_start(this.id); },
      stop: function () { return __jawn_audio_stop(this.id); }
    };
  }
  globalThis.jawnosWebAudio = {
    createContext: function () {
      return {
        sampleRate: __jawn_audio_sample_rate(),
        channels: __jawn_audio_channels(),
        destination: makeNode(__jawn_audio_destination(), "destination"),
        get currentTime() { return __jawn_audio_current_time(); },
        createGain: function () {
          var node = makeNode(__jawn_audio_create_gain(), "gain");
          node.gain = makeParam(node.id, 1, function (value) {
            return __jawn_audio_set_gain(node.id, value);
          });
          return node;
        },
        createOscillator: function () {
          var node = makeNode(__jawn_audio_create_oscillator(), "oscillator");
          node.frequency = makeParam(node.id, 440, function (value) {
            return __jawn_audio_set_frequency(node.id, value);
          });
          node.type = "sine";
          node.setType = function (name) {
            if (__jawn_audio_set_waveform(node.id, String(name))) { this.type = String(name); }
          };
          return node;
        },
        createBiquadFilter: function () {
          var node = makeNode(__jawn_audio_create_filter(), "biquadfilter");
          var kind = "lowpass";
          Object.defineProperty(node, "type", {
            get: function () { return kind; },
            set: function (name) {
              if (__jawn_audio_filter_type(node.id, String(name))) { kind = String(name); }
            }
          });
          node.frequency = makeParam(node.id, 350, function (value) {
            return __jawn_audio_filter_frequency(node.id, value);
          });
          node.Q = makeParam(node.id, 1, function (value) {
            return __jawn_audio_filter_q(node.id, value);
          });
          return node;
        },
        createDelay: function (maxDelayTime) {
          var node = makeNode(
            __jawn_audio_create_delay(Number(maxDelayTime) || 1), "delay"
          );
          node.delayTime = makeParam(node.id, 0, function (value) {
            return __jawn_audio_delay_time(node.id, value);
          });
          return node;
        },
        createStereoPanner: function () {
          var node = makeNode(__jawn_audio_create_stereo_panner(), "stereopanner");
          var pan = makeParam(node.id, 0, function (value) {
            return __jawn_audio_set_pan(node.id, value);
          });
          pan.linearRampToValueAtTime = function (value) {
            if (__jawn_audio_set_pan(node.id, Number(value))) {
              this.value = Number(value);
            }
          };
          node.pan = pan;
          return node;
        },
        createDynamicsCompressor: function () {
          var node = makeNode(__jawn_audio_create_compressor(), "dynamicscompressor");
          function param(name, host, initial) {
            var current = Number(initial);
            var apply = function (value) {
              var next = Number(value);
              if (host(node.id, next)) { current = next; }
            };
            var p = {
              setValueAtTime: function (value) { apply(value); },
              linearRampToValueAtTime: function (value) { apply(value); }
            };
            Object.defineProperty(p, "value", {
              get: function () { return current; },
              set: function (value) { apply(value); },
              enumerable: true
            });
            return p;
          }
          node.threshold = param("threshold", __jawn_audio_compressor_threshold, -24);
          node.knee = param("knee", __jawn_audio_compressor_knee, 30);
          node.ratio = param("ratio", __jawn_audio_compressor_ratio, 12);
          node.attack = param("attack", __jawn_audio_compressor_attack, 0.003);
          node.release = param("release", __jawn_audio_compressor_release, 0.25);
          return node;
        },
        createConvolver: function () {
          var node = makeNode(__jawn_audio_create_convolver(), "convolver");
          node.buffer = null;
          node.normalize = true;
          node.setBuffer = function (buffer) {
            var bufferId = buffer && buffer._id !== undefined ? buffer._id : Number(buffer);
            if (__jawn_audio_convolver_buffer(node.id, bufferId)) {
              this.buffer = buffer;
              return true;
            }
            return false;
          };
          return node;
        },
        createChannelMerger: function (channels) {
          return makeNode(
            __jawn_audio_create_channel_merger(Number(channels) || 2), "channelmerger"
          );
        },
        createChannelSplitter: function (channels) {
          return makeNode(
            __jawn_audio_create_channel_splitter(Number(channels) || 2), "channelsplitter"
          );
        },
        createPanner: function () {
          var node = makeNode(__jawn_audio_create_panner(), "panner");
          node.setPosition = function (x, y, z) {
            return !!__jawn_audio_panner_position(
              node.id, Number(x) || 0, Number(y) || 0, Number(z) || 0
            );
          };
          node.positionX = {
            value: 0,
            setValueAtTime: function (value) {
              if (__jawn_audio_panner_position(node.id, Number(value), node._y || 0, node._z || 0)) {
                node._x = Number(value);
                this.value = Number(value);
              }
            }
          };
          node.positionY = {
            value: 0,
            setValueAtTime: function (value) {
              if (__jawn_audio_panner_position(node.id, node._x || 0, Number(value), node._z || 0)) {
                node._y = Number(value);
                this.value = Number(value);
              }
            }
          };
          node.positionZ = {
            value: 0,
            setValueAtTime: function (value) {
              if (__jawn_audio_panner_position(node.id, node._x || 0, node._y || 0, Number(value))) {
                node._z = Number(value);
                this.value = Number(value);
              }
            }
          };
          return node;
        },
        createBuffer: function (channels, length, sampleRate) {
          var channelCount = Number(channels) || 1;
          var frameCount = Number(length) || 1;
          var rate = Number(sampleRate) || 44100;
          var id = Number(__jawn_audio_create_buffer(channelCount, frameCount, rate));
          var buffer = {
            _id: id,
            numberOfChannels: channelCount,
            length: frameCount,
            sampleRate: rate,
            duration: frameCount / rate,
            _channels: [],
            getChannelData: function (channel) {
              var index = Number(channel) || 0;
              if (!this._channels[index]) {
                var values = [];
                for (var i = 0; i < frameCount; i++) { values.push(0); }
                this._channels[index] = values;
              }
              return this._channels[index];
            },
            setChannelData: function (channel, data) {
              var index = Number(channel) || 0;
              var values = [];
              for (var i = 0; i < data.length; i++) { values.push(Number(data[i])); }
              this._channels[index] = values;
              var parts = [];
              for (var j = 0; j < values.length; j++) { parts.push(String(values[j])); }
              return !!__jawn_audio_write_channel(id, index, 0, parts.join(","));
            }
          };
          return buffer;
        },
        createBufferSource: function () {
          var node = makeNode(__jawn_audio_create_buffer_source(), "buffersource");
          node.buffer = null;
          node._loop = false;
          node.playbackRate = {
            value: 1,
            setValueAtTime: function (value) {
              if (__jawn_audio_buffer_source_rate(node.id, Number(value))) {
                this.value = Number(value);
              }
            }
          };
          node.setBuffer = function (buffer) {
            var bufferId = buffer && buffer._id !== undefined ? buffer._id : Number(buffer);
            if (__jawn_audio_buffer_source_set_buffer(node.id, bufferId)) {
              this.buffer = buffer;
              return true;
            }
            return false;
          };
          Object.defineProperty(node, "loop", {
            get: function () { return node._loop; },
            set: function (value) {
              if (__jawn_audio_buffer_source_loop(node.id, !!value)) {
                node._loop = !!value;
              }
            }
          });
          node.start = function (when, offset) {
            if (offset !== undefined && offset !== null) {
              if (!__jawn_audio_buffer_source_offset(node.id, Number(offset) || 0)) {
                return false;
              }
            }
            return __jawn_audio_start(node.id);
          };
          return node;
        },
        createAnalyser: function () {
          var node = makeNode(__jawn_audio_create_analyser(), "analyser");
          node.getFloatTimeDomainData = function (array) {
            var data = JSON.parse(String(__jawn_audio_analyser_time_domain(node.id)));
            var count = Math.min(array.length, data.length);
            for (var i = 0; i < count; i += 1) { array[i] = data[i]; }
            return array;
          };
          node.getFloatFrequencyData = function (array) {
            var data = JSON.parse(String(__jawn_audio_analyser_frequency(node.id)));
            var count = Math.min(array.length, data.length);
            for (var i = 0; i < count; i += 1) { array[i] = data[i]; }
            return array;
          };
          Object.defineProperty(node, "fftSize", {
            get: function () { return __jawn_audio_analyser_fft_size(node.id); },
            set: function (value) {
              __jawn_audio_set_analyser_fft_size(node.id, Number(value));
            }
          });
          Object.defineProperty(node, "frequencyBinCount", {
            get: function () { return __jawn_audio_analyser_fft_size(node.id) / 2; }
          });
          Object.defineProperty(node, "smoothingTimeConstant", {
            get: function () { return __jawn_audio_analyser_smoothing(node.id); },
            set: function (value) {
              __jawn_audio_set_analyser_smoothing(node.id, Number(value));
            }
          });
          return node;
        },
        createWaveShaper: function () {
          var node = makeNode(__jawn_audio_create_wave_shaper(), "waveshaper");
          node.curve = null;
          node.setCurve = function (curve) {
            if (curve === null || curve === undefined) {
              node.curve = null;
              return false;
            }
            var values = [];
            for (var i = 0; i < curve.length; i += 1) {
              values.push(Number(curve[i]));
            }
            if (__jawn_audio_wave_shaper_set_curve(node.id, JSON.stringify(values))) {
              node.curve = JSON.parse(String(__jawn_audio_wave_shaper_curve(node.id)));
              return true;
            }
            return false;
          };
          return node;
        },
        render: function (frames) {
          return JSON.parse(String(__jawn_audio_render(Number(frames) || 0)));
        },
        renderStereo: function (frames) {
          return JSON.parse(String(__jawn_audio_render_stereo(Number(frames) || 0)));
        },
        present: function (frames) {
          return JSON.parse(String(__jawn_audio_present(Number(frames) || 0)));
        }
      };
    }
  };
  function jawnAudioPromise() {
    if (typeof Promise !== 'undefined' && Promise.resolve) { return Promise.resolve(); }
    return {
      then: function (fn) { if (typeof fn === 'function') { fn(); } return this; },
      catch: function () { return this; },
      finally: function (fn) { if (typeof fn === 'function') { fn(); } return this; }
    };
  }
  function JawnAudioContext() {
    var ctx = globalThis.jawnosWebAudio.createContext();
    ctx.state = 'running';
    ctx.resume = function () {
      if (typeof __jawn_audio_output_start === 'function') { __jawn_audio_output_start(); }
      this.state = 'running';
      return jawnAudioPromise();
    };
    ctx.suspend = function () {
      if (typeof __jawn_audio_output_stop === 'function') { __jawn_audio_output_stop(); }
      this.state = 'suspended';
      return jawnAudioPromise();
    };
    ctx.close = function () {
      if (typeof __jawn_audio_output_stop === 'function') { __jawn_audio_output_stop(); }
      this.state = 'closed';
      return jawnAudioPromise();
    };
    ctx.decodeAudioData = function () { return jawnAudioPromise(); };
    if (typeof __jawn_audio_output_start === 'function') { __jawn_audio_output_start(); }
    return ctx;
  }
  try {
    if (typeof globalThis.AudioContext === 'undefined') { globalThis.AudioContext = JawnAudioContext; }
    if (typeof globalThis.webkitAudioContext === 'undefined') {
      globalThis.webkitAudioContext = JawnAudioContext;
    }
  } catch (e) {}
})();
"#;

fn samples_json(samples: &[f32]) -> String {
    let text: Vec<String> = samples.iter().map(|sample| format!("{sample:.6}")).collect();
    format!("[{}]", text.join(","))
}

fn parse_sample_list(text: &str) -> Result<Vec<f32>, JsError> {
    let text = text.trim().trim_start_matches('[').trim_end_matches(']');
    let mut samples = Vec::new();
    for part in text.split(|ch: char| ch == ',' || ch.is_whitespace()) {
        let part = part.trim();
        if part.is_empty() {
            continue;
        }
        let value: f32 = part
            .parse()
            .map_err(|_| JsError::new(format!("bad audio sample {part:?}")))?;
        if !value.is_finite() {
            return Err(JsError::new("audio sample must be finite"));
        }
        samples.push(value);
        if samples.len() > MAX_AUDIO_BUFFER_FRAMES * 8 {
            return Err(JsError::new("audio sample list is too long"));
        }
    }
    Ok(samples)
}

fn u32_arg(value: Option<&JsValue>, what: &str) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .ok_or_else(|| JsError::new(format!("{what} must be a non-negative number")))?;
    Ok(number as u32)
}

fn id_arg(value: Option<&JsValue>) -> Result<u32, JsError> {
    let number = value
        .and_then(JsValue::as_f64)
        .filter(|number| *number >= 0.0 && *number <= u32::MAX as f64)
        .ok_or_else(|| JsError::new("audio node id must be a non-negative number"))?;
    Ok(number as u32)
}

fn number_arg(value: Option<&JsValue>, what: &str) -> Result<f64, JsError> {
    value
        .and_then(JsValue::as_f64)
        .filter(|number| number.is_finite())
        .ok_or_else(|| JsError::new(format!("{what} must be a number")))
}

fn string_arg(value: Option<&JsValue>, what: &str) -> Result<String, JsError> {
    value
        .and_then(JsValue::as_str)
        .map(|text| text.to_string())
        .ok_or_else(|| JsError::new(format!("{what} must be a string")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime::test_support::RecordingRuntime;
    use crate::Page;

    fn assert_close(actual: &[f32], expected: &[f32]) {
        assert_eq!(actual.len(), expected.len());
        for (index, (left, right)) in actual.iter().zip(expected).enumerate() {
            assert!(
                (left - right).abs() < 1e-4,
                "sample {index}: got {left}, expected {right}"
            );
        }
    }

    #[test]
    fn audio_context_renders_oscillator_sine_and_gain() {
        let context = AudioContext::new(1000);
        assert_eq!(context.sample_rate(), 1000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 250.0));
        context.connect(oscillator, destination).unwrap();
        assert!(context.start(oscillator));
        let samples = context.render(4);
        assert_close(&samples, &[0.0, 1.0, 0.0, -1.0]);
        assert!((context.current_time() - 0.004).abs() < 1e-9);

        let gain = context.create_gain();
        assert!(context.set_gain(gain, 0.5));
        context.connect(oscillator, gain).unwrap();
        context.connect(gain, destination).unwrap();
        assert!(context.disconnect(oscillator, destination));
        let samples = context.render(4);
        assert_close(&samples, &[0.0, 0.5, 0.0, -0.5]);
    }

    #[test]
    fn audio_context_waveforms_stop_and_restart() {
        let context = AudioContext::new(1000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 250.0));
        assert!(context.set_waveform(oscillator, Waveform::Square));
        context.connect(oscillator, destination).unwrap();
        context.start(oscillator);
        assert_close(&context.render(4), &[1.0, 1.0, -1.0, -1.0]);

        assert!(context.set_waveform(oscillator, Waveform::Sawtooth));
        assert_close(&context.render(4), &[-1.0, -0.5, 0.0, 0.5]);

        assert!(context.set_waveform(oscillator, Waveform::Triangle));
        assert_close(&context.render(4), &[-1.0, 0.0, 1.0, 0.0]);

        assert!(context.stop(oscillator));
        assert_close(&context.render(2), &[0.0, 0.0]);
        assert!(!context.stop(oscillator));
        assert!(context.start(oscillator));
        assert_eq!(context.render(1).len(), 1);
    }

    #[test]
    fn audio_context_rejects_cycles_self_and_invalid_nodes() {
        let context = AudioContext::new(8000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        let gain = context.create_gain();
        let second_gain = context.create_gain();
        assert!(context.connect(oscillator, oscillator).is_err());
        assert!(context.connect(destination, gain).is_err());
        assert!(context.connect(oscillator, destination).is_ok());
        assert!(context.connect(oscillator, destination).is_err());
        assert!(context.connect(oscillator, gain).is_ok());
        assert!(context.connect(gain, second_gain).is_ok());
        assert!(context.connect(second_gain, oscillator).is_err());
        assert!(context.connect(gain, oscillator).is_err());
        assert!(context.connect(gain, gain).is_err());
        assert!(context.connect(99, gain).is_err());
        assert!(!context.set_gain(oscillator, 1.0));
        assert!(!context.set_frequency(gain, 100.0));
        assert!(!context.start(destination));
        assert!(context.disconnect(oscillator, gain));
        assert!(!context.disconnect(oscillator, gain));
        assert_eq!(context.node_count(), 4);
    }

    #[test]
    fn audio_context_renders_stereo_and_device_sink() {
        let context = AudioContext::new(1000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 250.0));
        context.connect(oscillator, destination).unwrap();
        assert!(context.start(oscillator));
        assert_eq!(context.channels(), 2);
        assert_close(&context.render_stereo(4), &[0.0, 0.0, 1.0, 1.0, 0.0, 0.0, -1.0, -1.0]);

        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 250.0));
        context.connect(oscillator, destination).unwrap();
        assert!(context.start(oscillator));
        let mut sink = RecordingAudioSink::new();
        let block = context.render_to_sink(2, &mut sink);
        assert_eq!(block.sample_rate, 1000);
        assert_eq!(block.channels, 2);
        assert_eq!(block.samples.len(), 4);
        assert_eq!(sink.blocks().len(), 1);
        assert_eq!(sink.blocks()[0], block);
        assert_eq!(sink.total_frames(), 2);
        assert_eq!(context.rendered_blocks(), 1);
        assert_eq!(context.last_block(), Some(block));
        let presented = context.present(1);
        assert_eq!(presented.samples.len(), 2);
        assert_eq!(context.rendered_blocks(), 2);
        sink.clear();
        assert!(sink.blocks().is_empty());
    }

    #[test]
    fn web_audio_stereo_and_sink_host_functions_cross_the_seam() {
        let context = AudioContext::new(1000);
        let mut runtime = RecordingRuntime::new();
        context.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("renderStereo"))
            .expect("the stereo/sink shim is installed");
        assert!(shim.contains("present"));
        assert_eq!(
            runtime.call_global("__jawn_audio_channels", &[]).unwrap(),
            JsValue::Number(2.0)
        );
        let oscillator = runtime
            .call_global("__jawn_audio_create_oscillator", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        let destination = runtime
            .call_global("__jawn_audio_destination", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global("__jawn_audio_set_frequency", &[oscillator.into(), 250.0.into()])
            .unwrap();
        runtime
            .call_global("__jawn_audio_connect", &[oscillator.into(), destination.into()])
            .unwrap();
        runtime
            .call_global("__jawn_audio_start", &[oscillator.into()])
            .unwrap();
        let stereo = runtime
            .call_global("__jawn_audio_render_stereo", &[2.0.into()])
            .unwrap();
        let stereo = stereo.as_str().unwrap();
        assert_eq!(stereo, "[0.000000,0.000000,1.000000,1.000000]");
        let presented = runtime
            .call_global("__jawn_audio_present", &[2.0.into()])
            .unwrap();
        let presented = presented.as_str().unwrap();
        assert!(presented.contains("\"sampleRate\":1000"), "{presented}");
        assert!(presented.contains("\"channels\":2"), "{presented}");
        assert!(presented.contains("\"samples\":["), "{presented}");
        assert_eq!(context.rendered_blocks(), 1);
    }

    #[test]
    fn web_audio_host_functions_cross_the_runtime_seam() {
        let context = AudioContext::new(1000);
        let mut runtime = RecordingRuntime::new();
        context.install_host_functions(&mut runtime).unwrap();
        assert!(runtime
            .evals
            .iter()
            .any(|script| script.contains("jawnosWebAudio")));
        let oscillator = runtime
            .call_global("__jawn_audio_create_oscillator", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        let destination = runtime
            .call_global("__jawn_audio_destination", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global("__jawn_audio_set_frequency", &[oscillator.into(), 250.0.into()])
            .unwrap();
        runtime
            .call_global("__jawn_audio_connect", &[oscillator.into(), destination.into()])
            .unwrap();
        runtime
            .call_global("__jawn_audio_start", &[oscillator.into()])
            .unwrap();
        let rendered = runtime
            .call_global("__jawn_audio_render", &[4.0.into()])
            .unwrap();
        let rendered = rendered.as_str().unwrap();
        assert_eq!(rendered, "[0.000000,1.000000,0.000000,-1.000000]");
        assert_eq!(
            runtime
                .call_global("__jawn_audio_sample_rate", &[])
                .unwrap(),
            JsValue::Number(1000.0)
        );
    }

    #[test]
    fn scheduled_automation_ramps_targets_and_cancels() {
        let context = AudioContext::new(1000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_waveform(oscillator, Waveform::Square));
        assert!(context.set_frequency(oscillator, 250.0));
        let gain = context.create_gain();
        context.connect(oscillator, gain).unwrap();
        context.connect(gain, destination).unwrap();
        context.start(oscillator);
        assert!(context.set_value_at_time(gain, 0.0, 0.0));
        assert!(context.linear_ramp_to_value_at_time(gain, 1.0, 0.003));
        assert_close(&context.render(4), &[0.0, 1.0 / 3.0, -2.0 / 3.0, -1.0]);

        let exponential = AudioContext::new(1000);
        let gain = exponential.create_gain();
        assert!(exponential.set_value_at_time(gain, 1.0, 0.0));
        assert!(exponential.exponential_ramp_to_value_at_time(gain, 4.0, 0.002));
        let value = exponential.parameter_value_at(gain, 0.001).unwrap();
        assert!((value - 2.0).abs() < 1e-6, "mid-ramp value {value}");

        let target = AudioContext::new(1000);
        let gain = target.create_gain();
        assert!(target.set_value_at_time(gain, 10.0, 0.0));
        assert!(target.set_target_at_time(gain, 0.0, 0.0, 0.001));
        let value = target.parameter_value_at(gain, 0.001).unwrap();
        assert!((value - 10.0 * (-1.0f64).exp()).abs() < 1e-4, "target value {value}");

        assert!(target.cancel_scheduled_values(gain, 0.0));
        let value = target.parameter_value_at(gain, 0.001).unwrap();
        assert!((value - 1.0).abs() < 1e-6, "cancelled schedule falls back to base: {value}");
        let destination = target.destination();
        assert!(!target.set_value_at_time(destination, 1.0, 0.0));
        assert!(!target.set_value_at_time(gain, 1.0, -1.0));
        assert!(!target.set_target_at_time(gain, 1.0, 0.0, -1.0));
        assert!(target.parameter_value_at(destination, 0.0).is_none());
    }

    #[test]
    fn automation_host_functions_and_shim_cross_the_seam() {
        let context = AudioContext::new(1000);
        let mut runtime = RecordingRuntime::new();
        context.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("setTargetAtTime"))
            .expect("the automation shim is installed");
        for needle in [
            "linearRampToValueAtTime",
            "exponentialRampToValueAtTime",
            "cancelScheduledValues",
            "valueAtTime",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the audio shim");
        }
        let gain = runtime
            .call_global("__jawn_audio_create_gain", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        runtime
            .call_global(
                "__jawn_audio_set_value_at_time",
                &[gain.into(), 2.0.into(), 0.0.into()],
            )
            .unwrap();
        runtime
            .call_global(
                "__jawn_audio_linear_ramp",
                &[gain.into(), 4.0.into(), 0.002.into()],
            )
            .unwrap();
        let value = runtime
            .call_global(
                "__jawn_audio_param_value_at",
                &[gain.into(), 0.001.into()],
            )
            .unwrap();
        assert_eq!(value, JsValue::Number(3.0));
    }

    #[test]
    fn audio_biquad_filter_shapes_low_and_high_frequencies() {
        let context = AudioContext::new(8000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 1500.0));
        context.connect(oscillator, destination).unwrap();
        context.start(oscillator);
        let raw = context.render(4000);
        let raw_rms = (raw.iter().map(|sample| sample * sample).sum::<f32>() / raw.len() as f32).sqrt();
        assert!(raw_rms > 0.5, "raw oscillator RMS {raw_rms}");

        let high = AudioContext::new(8000);
        let destination = high.destination();
        let oscillator = high.create_oscillator();
        assert!(high.set_frequency(oscillator, 1500.0));
        let filter = high.create_biquad_filter();
        assert_eq!(high.filter_type(filter), Some(FilterKind::Lowpass));
        assert!(high.set_filter_frequency(filter, 150.0));
        assert!(high.set_filter_q(filter, 0.707));
        assert!(high.set_filter_type(filter, "lowpass"));
        high.connect(oscillator, filter).unwrap();
        high.connect(filter, destination).unwrap();
        high.start(oscillator);
        let low = high.render(4000);
        let low_rms = (low.iter().map(|sample| sample * sample).sum::<f32>() / low.len() as f32).sqrt();
        assert!(low_rms < raw_rms * 0.25, "lowpass RMS {low_rms} vs raw {raw_rms}");

        let pass = AudioContext::new(8000);
        let destination = pass.destination();
        let oscillator = pass.create_oscillator();
        assert!(pass.set_frequency(oscillator, 1500.0));
        let filter = pass.create_biquad_filter();
        assert!(pass.set_filter_type(filter, "highpass"));
        assert!(pass.set_filter_frequency(filter, 150.0));
        pass.connect(oscillator, filter).unwrap();
        pass.connect(filter, destination).unwrap();
        pass.start(oscillator);
        let highpass = pass.render(4000);
        let high_rms = (highpass.iter().map(|sample| sample * sample).sum::<f32>() / highpass.len() as f32).sqrt();
        assert!(high_rms > raw_rms * 0.7, "highpass RMS {high_rms} vs raw {raw_rms}");

        assert!(!pass.set_filter_type(filter, "nope"));
    }

    #[test]
    fn audio_delay_node_shifts_samples_and_clamps_time() {
        let context = AudioContext::new(1000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 250.0));
        let delay = context.create_delay(0.05);
        assert_eq!(context.delay_time(delay), Some(0.0));
        assert!(context.set_delay_time(delay, 0.002));
        assert_eq!(context.delay_time(delay), Some(0.002));
        context.connect(oscillator, delay).unwrap();
        context.connect(delay, destination).unwrap();
        context.start(oscillator);
        assert_close(&context.render(6), &[0.0, 0.0, 0.0, 1.0, 0.0, -1.0]);
        assert!(!context.set_delay_time(delay, f64::NAN));
        assert!(context.set_delay_time(delay, 10.0));
        assert_eq!(context.delay_time(delay), Some(0.05));
    }

    #[test]
    fn audio_filter_and_delay_host_functions_cross_the_seam() {
        let context = AudioContext::new(1000);
        let mut runtime = RecordingRuntime::new();
        context.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("createBiquadFilter"))
            .expect("the filter/delay shim is installed");
        assert!(shim.contains("createDelay"));
        let filter = runtime
            .call_global("__jawn_audio_create_filter", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_audio_filter_type", &[filter.into(), "highpass".into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_audio_filter_frequency", &[filter.into(), 800.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_audio_filter_q", &[filter.into(), 2.0.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        let delay = runtime
            .call_global("__jawn_audio_create_delay", &[0.5.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_audio_delay_time", &[delay.into(), 0.25.into()])
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(context.filter_type(filter as u32), Some(FilterKind::Highpass));
        assert_eq!(context.delay_time(delay as u32), Some(0.25));
    }

    #[test]
    fn audio_stereo_panner_gains_clamp_and_node_round_trip() {
        let centre = stereo_pan_gains(0.0);
        assert!((centre.0 - 0.70710678).abs() < 1e-6);
        assert!((centre.1 - 0.70710678).abs() < 1e-6);
        let left = stereo_pan_gains(-1.0);
        assert!((left.0 - 1.0).abs() < 1e-6 && left.1.abs() < 1e-6);
        let right = stereo_pan_gains(1.0);
        assert!(right.0.abs() < 1e-6 && (right.1 - 1.0).abs() < 1e-6);
        let over_left = stereo_pan_gains(-2.5);
        assert!((over_left.0 - 1.0).abs() < 1e-6 && over_left.1.abs() < 1e-6);
        let over_right = stereo_pan_gains(2.5);
        assert!(over_right.0.abs() < 1e-6 && (over_right.1 - 1.0).abs() < 1e-6);
        for bad in [f64::NAN, f64::INFINITY, f64::NEG_INFINITY] {
            let gains = stereo_pan_gains(bad);
            assert!(gains.0.is_finite() && gains.1.is_finite());
            assert!((gains.0 - 0.70710678).abs() < 1e-6);
            assert!((gains.1 - 0.70710678).abs() < 1e-6);
        }

        let context = AudioContext::new(1000);
        let panner = context.create_stereo_panner();
        assert!(panner > 0);
        assert_eq!(context.pan(panner), Some(0.0));
        assert!(context.set_pan(panner, 0.5));
        assert_eq!(context.pan(panner), Some(0.5));
        assert!(context.set_pan(panner, 4.0));
        assert_eq!(context.pan(panner), Some(1.0));
        assert!(context.set_pan(panner, -4.0));
        assert_eq!(context.pan(panner), Some(-1.0));
        assert!(!context.set_pan(panner, f64::NAN));
        assert_eq!(context.pan(panner), Some(-1.0));
        assert!(!context.set_pan(panner, f64::INFINITY));
        assert_eq!(context.pan(panner), Some(-1.0));
        let destination = context.destination();
        assert_eq!(context.pan(destination), None);
        assert!(!context.set_pan(destination, 0.0));
    }

    #[test]
    fn audio_buffer_source_plays_offset_loop_and_rate() {
        let context = AudioContext::new(1000);
        let destination = context.destination();
        let buffer = context.create_buffer(1, 4, 1000).unwrap();
        assert!(context.write_buffer(buffer, 0, &[0.0, 1.0, 0.5, -0.5]));
        let source = context.create_buffer_source();
        assert!(context.set_buffer_source_buffer(source, buffer));
        context.connect(source, destination).unwrap();
        assert!(context.start(source));
        assert_close(&context.render(6), &[0.0, 1.0, 0.5, -0.5, 0.0, 0.0]);

        assert!(context.set_buffer_source_loop(source, true));
        assert!(context.start(source));
        assert_close(&context.render(6), &[0.0, 1.0, 0.5, -0.5, 0.0, 1.0]);

        assert!(context.start_buffer_source(source, 0.002));
        assert_close(&context.render(4), &[0.5, -0.5, 0.0, 1.0]);

        assert!(context.set_buffer_source_playback_rate(source, 0.5));
        assert!(context.start_buffer_source(source, 0.0));
        assert_close(&context.render(6), &[0.0, 0.5, 1.0, 0.75, 0.5, 0.0]);

        assert!(!context.set_buffer_source_buffer(source, 999));
        assert!(!context.set_buffer_source_offset(source, -1.0));
        assert!(!context.set_buffer_source_playback_rate(source, -1.0));
        assert!(!context.write_buffer(buffer, 3, &[0.0, 0.0]));
        assert!(context.create_buffer(0, 4, 1000).is_err());
        assert!(context.create_buffer(1, 0, 1000).is_err());
        assert!(context.create_buffer(1, 4, 0).is_err());
        assert!(context.create_oscillator() > 0);
        assert!(context
            .connect(context.create_oscillator(), source)
            .is_err());

        let stereo = AudioContext::new(1000);
        let buffer = stereo.create_buffer(2, 2, 1000).unwrap();
        assert!(stereo.write_buffer_channel(buffer, 0, 0, &[1.0, -1.0]));
        assert!(stereo.write_buffer_channel(buffer, 1, 0, &[0.5, -0.5]));
        assert!(!stereo.write_buffer_channel(buffer, 2, 0, &[0.0]));
        assert!(!stereo.write_buffer_channel(buffer, 0, 1, &[0.0, 0.0]));
        let source = stereo.create_buffer_source();
        assert!(stereo.set_buffer_source_buffer(source, buffer));
        stereo
            .connect(source, stereo.destination())
            .unwrap();
        assert!(stereo.start(source));
        assert_close(&stereo.render(2), &[0.75, -0.75]);
    }

    #[test]
    fn audio_buffer_source_host_functions_cross_the_seam() {
        let context = AudioContext::new(1000);
        let mut runtime = RecordingRuntime::new();
        context.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("createBufferSource"))
            .expect("the buffer source shim is installed");
        assert!(shim.contains("createBuffer"));
        let buffer = runtime
            .call_global(
                "__jawn_audio_create_buffer",
                &[1.0.into(), 4.0.into(), 1000.0.into()],
            )
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_write_buffer",
                    &[buffer.into(), 0.0.into(), "0,1,0.5,-0.5".into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        let info = runtime
            .call_global("__jawn_audio_buffer_info", &[buffer.into()])
            .unwrap();
        assert!(info.as_str().unwrap().contains("\"frames\":4"));
        let source = runtime
            .call_global("__jawn_audio_create_buffer_source", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_buffer_source_set_buffer",
                    &[source.into(), buffer.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        let destination = runtime
            .call_global("__jawn_audio_destination", &[])
            .unwrap();
        runtime
            .call_global("__jawn_audio_connect", &[source.into(), destination])
            .unwrap();
        runtime
            .call_global("__jawn_audio_start", &[source.into()])
            .unwrap();
        let rendered = runtime
            .call_global("__jawn_audio_render", &[4.0.into()])
            .unwrap();
        assert_eq!(
            rendered.as_str().unwrap(),
            "[0.000000,1.000000,0.500000,-0.500000]"
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_buffer_source_loop",
                    &[source.into(), true.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_buffer_source_rate",
                    &[source.into(), 0.5.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_buffer_source_offset",
                    &[source.into(), 0.002.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
    }

    #[test]
    fn audio_analyser_measures_time_and_frequency_and_passes_through() {
        let context = AudioContext::new(1000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 125.0));
        let analyser = context.create_analyser();
        assert_eq!(context.analyser_fft_size(analyser), Some(1024));
        assert_eq!(context.analyser_smoothing(analyser), Some(0.8));
        assert!(context.set_analyser_fft_size(analyser, 8));
        assert_eq!(context.analyser_fft_size(analyser), Some(8));
        assert!(!context.set_analyser_fft_size(analyser, 7));
        assert!(!context.set_analyser_fft_size(analyser, 4));
        assert_eq!(context.analyser_fft_size(analyser), Some(8));
        assert!(context.set_analyser_smoothing(analyser, 0.0));
        assert_eq!(context.analyser_smoothing(analyser), Some(0.0));
        assert!(context.set_analyser_smoothing(analyser, 5.0));
        assert_eq!(context.analyser_smoothing(analyser), Some(1.0));
        assert!(context.set_analyser_smoothing(analyser, 0.0));
        assert!(!context.set_analyser_smoothing(analyser, f64::NAN));

        context.connect(oscillator, analyser).unwrap();
        context.connect(analyser, destination).unwrap();
        context.start(oscillator);
        let samples = context.render(16);
        assert!(
            samples.iter().any(|sample| sample.abs() > 0.1),
            "the analyser passes its input through: {samples:?}"
        );
        let time_domain = context.analyser_time_domain_data(analyser).unwrap();
        assert_eq!(time_domain.len(), 8);
        assert!(time_domain.iter().any(|sample| sample.abs() > 0.1));
        assert!((time_domain[7] - samples[15]).abs() < 1e-6);
        let bins = context.analyser_frequency_data(analyser).unwrap();
        assert_eq!(bins.len(), 4);
        let peak = bins
            .iter()
            .enumerate()
            .max_by(|a, b| a.1.partial_cmp(b.1).unwrap())
            .unwrap()
            .0;
        assert_eq!(peak, 1, "bins {bins:?}");
        assert!(bins[1] > 0.5, "bins {bins:?}");
        assert!(context.set_analyser_smoothing(analyser, 1.0));
        let frozen = context.analyser_frequency_data(analyser).unwrap();
        assert!((frozen[1] - bins[1]).abs() < 1e-5, "frozen {frozen:?} vs {bins:?}");
        assert!(context.analyser_frequency_data(destination).is_none());
        assert!(!context.set_analyser_fft_size(destination, 8));
    }

    #[test]
    fn audio_wave_shaper_curve_identity_interpolates_and_host_seam() {
        assert_eq!(shape_curve(&[], 0.3), 0.3);
        assert_eq!(shape_curve(&[0.25], -0.7), 0.25);
        assert!((shape_curve(&[-1.0, 0.0, 1.0], -0.5) - (-0.5)).abs() < 1e-6);
        assert!((shape_curve(&[-1.0, 0.0, 1.0], 0.25) - 0.25).abs() < 1e-6);
        assert!((shape_curve(&[-1.0, 0.0, 1.0], 2.0) - 1.0).abs() < 1e-6);
        assert!((shape_curve(&[-1.0, 1.0], 0.0) - 0.0).abs() < 1e-6);

        let context = AudioContext::new(1000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 125.0));
        let shaper = context.create_wave_shaper();
        assert_eq!(context.wave_shaper_curve(shaper), Some(Vec::new()));
        context.connect(oscillator, shaper).unwrap();
        context.connect(shaper, destination).unwrap();
        context.start(oscillator);
        let identity = context.render(4);
        assert!(identity.iter().any(|sample| sample.abs() > 0.1), "identity curve {identity:?}");
        assert!(context.set_wave_shaper_curve(shaper, &[0.5, 0.5, 0.5]));
        let flat = context.render(4);
        for sample in &flat {
            assert!((sample - 0.5).abs() < 1e-6, "flat curve {flat:?}");
        }
        assert!(!context.set_wave_shaper_curve(shaper, &[]));
        assert!(!context.set_wave_shaper_curve(shaper, &[f32::NAN]));
        assert_eq!(context.wave_shaper_curve(shaper), Some(vec![0.5, 0.5, 0.5]));
        assert!(context.wave_shaper_curve(destination).is_none());
        assert!(!context.set_wave_shaper_curve(destination, &[1.0]));

        let context = AudioContext::new(1000);
        let mut runtime = RecordingRuntime::new();
        context.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("createAnalyser"))
            .expect("the analyser shim is installed");
        for needle in [
            "createWaveShaper",
            "getFloatTimeDomainData",
            "getFloatFrequencyData",
            "smoothingTimeConstant",
            "setCurve",
            "frequencyBinCount",
        ] {
            assert!(shim.contains(needle), "{needle} missing from the audio shim");
        }
        let analyser = runtime
            .call_global("__jawn_audio_create_analyser", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_audio_analyser_fft_size", &[analyser.into()])
                .unwrap(),
            JsValue::Number(1024.0)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_set_analyser_fft_size",
                    &[analyser.into(), 8.0.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_set_analyser_fft_size",
                    &[analyser.into(), 7.0.into()],
                )
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_set_analyser_smoothing",
                    &[analyser.into(), 0.0.into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        let time_domain = runtime
            .call_global("__jawn_audio_analyser_time_domain", &[analyser.into()])
            .unwrap();
        let time_text = time_domain.as_str().unwrap();
        assert!(time_text.starts_with("[0.000000,"), "time domain {time_text}");
        let frequency = runtime
            .call_global("__jawn_audio_analyser_frequency", &[analyser.into()])
            .unwrap();
        let frequency_text = frequency.as_str().unwrap();
        assert_eq!(frequency_text.split(',').count(), 4, "frequency {frequency_text}");

        let shaper = runtime
            .call_global("__jawn_audio_create_wave_shaper", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_wave_shaper_set_curve",
                    &[shaper.into(), "[0,0.5,1]".into()],
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            runtime
                .call_global("__jawn_audio_wave_shaper_curve", &[shaper.into()])
                .unwrap(),
            JsValue::String("[0.000000,0.500000,1.000000]".to_string())
        );
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_wave_shaper_set_curve",
                    &[shaper.into(), "[]".into()],
                )
                .unwrap(),
            JsValue::Bool(false)
        );
    }

    #[test]
    fn page_web_audio_wiring_exposes_the_context() {
        let page = Page::parse("<p>hi</p>");
        assert_eq!(page.audio.sample_rate(), 48_000);
        let mut runtime = RecordingRuntime::new();
        page.install_web_audio_host_functions(&mut runtime)
            .unwrap();
        assert_eq!(
            runtime
                .call_global("__jawn_audio_sample_rate", &[])
                .unwrap(),
            JsValue::Number(48_000.0)
        );
    }

    #[test]
    fn audio_dynamics_compressor_attenuates_and_round_trips() {
        let context = AudioContext::new(1000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 250.0));
        let compressor = context.create_dynamics_compressor();
        assert_eq!(context.compressor_param(compressor, "threshold"), Some(-24.0));
        assert!(context.set_compressor_threshold(compressor, -40.0));
        assert!(context.set_compressor_ratio(compressor, 10.0));
        assert!(context.set_compressor_attack(compressor, 0.0));
        assert!(context.set_compressor_release(compressor, 0.0));
        assert!(!context.set_compressor_ratio(compressor, f64::NAN));
        assert_eq!(context.compressor_param(compressor, "ratio"), Some(10.0));
        assert_eq!(context.compressor_param(destination, "ratio"), None);
        assert!(context.connect(oscillator, compressor).is_ok());
        assert!(context.connect(compressor, destination).is_ok());
        assert!(context.start(oscillator));
        let out = context.render(4);
        assert!(out.iter().all(|value| value.is_finite()), "{out:?}");
        assert!(out[1].abs() < 0.5, "compressed peak {out:?}");
    }

    #[test]
    fn audio_convolver_impulse_and_host_seam() {
        let context = AudioContext::new(1000);
        let destination = context.destination();
        let buffer = context.create_buffer(1, 1, 1000).unwrap();
        assert!(context.write_buffer(buffer, 0, &[1.0]));
        let convolver = context.create_convolver();
        assert_eq!(context.convolver_buffer(convolver), None);
        assert!(!context.set_convolver_buffer(convolver, 999));
        assert!(context.set_convolver_buffer(convolver, buffer));
        assert_eq!(context.convolver_buffer(convolver), Some(buffer));
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 250.0));
        assert!(context.connect(oscillator, convolver).is_ok());
        assert!(context.connect(convolver, destination).is_ok());
        assert!(context.start(oscillator));
        assert_close(&context.render(4), &[0.0, 1.0, 0.0, -1.0]);
    }

    #[test]
    fn audio_channel_merger_splitter_and_panner_nodes() {
        let context = AudioContext::new(1000);
        assert_eq!(context.channel_count(context.create_channel_merger(2)), Some(2));
        assert_eq!(context.channel_count(context.create_channel_splitter(4)), Some(4));
        assert_eq!(context.channel_count(context.create_channel_merger(99)), Some(32));
        let destination = context.destination();
        let panner = context.create_panner();
        assert_eq!(context.panner_position(panner), Some((0.0, 0.0, 0.0)));
        assert!(context.set_panner_position(panner, -1.0, 0.0, 0.0));
        assert_eq!(context.panner_position(panner), Some((-1.0, 0.0, 0.0)));
        assert!(!context.set_panner_position(panner, f64::NAN, 0.0, 0.0));
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 250.0));
        assert!(context.connect(oscillator, panner).is_ok());
        assert!(context.connect(panner, destination).is_ok());
        assert!(context.start(oscillator));
        let stereo = context.render_stereo(4);
        assert_close(
            &stereo,
            &[0.0, 0.0, 1.0, 0.0, 0.0, 0.0, -1.0, 0.0],
        );
    }

    #[test]
    fn audio_stereo_panner_applies_gains_in_stereo_render() {
        let context = AudioContext::new(1000);
        let destination = context.destination();
        let oscillator = context.create_oscillator();
        assert!(context.set_frequency(oscillator, 250.0));
        let panner = context.create_stereo_panner();
        assert!(context.set_pan(panner, -1.0));
        let gain = context.create_gain();
        assert!(context.set_gain(gain, 1.0));
        assert!(context.connect(oscillator, panner).is_ok());
        assert!(context.connect(panner, gain).is_ok());
        assert!(context.connect(gain, destination).is_ok());
        assert!(context.start(oscillator));
        assert_close(
            &context.render_stereo(4),
            &[0.0, 0.0, 1.0, 0.0, 0.0, 0.0, -1.0, 0.0],
        );

        let right_osc = context.create_oscillator();
        assert!(context.set_frequency(right_osc, 250.0));
        let right_panner = context.create_stereo_panner();
        assert!(context.set_pan(right_panner, 1.0));
        assert!(context.connect(right_osc, right_panner).is_ok());
        assert!(context.connect(right_panner, destination).is_ok());
        assert!(context.start(right_osc));
        let stereo = context.render_stereo(4);
        assert!(stereo[1].abs() > 0.0 || stereo[3].abs() > 0.0, "{stereo:?}");
    }

    #[test]
    fn audio_new_nodes_host_functions_and_shim_cross_the_seam() {
        let context = AudioContext::new(1000);
        let mut runtime = RecordingRuntime::new();
        context.install_host_functions(&mut runtime).unwrap();
        assert!(runtime.evals.iter().any(|script| {
            script.contains("createDynamicsCompressor")
                && script.contains("createConvolver")
                && script.contains("createChannelMerger")
                && script.contains("createChannelSplitter")
                && script.contains("createPanner")
        }));
        let compressor = runtime
            .call_global("__jawn_audio_create_compressor", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_compressor_threshold",
                    &[compressor.into(), (-30.0).into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            context.compressor_param(compressor as u32, "threshold"),
            Some(-30.0)
        );
        let convolver = runtime
            .call_global("__jawn_audio_create_convolver", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        let buffer = context.create_buffer(1, 1, 1000).unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_convolver_buffer",
                    &[convolver.into(), (buffer as f64).into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(context.convolver_buffer(convolver as u32), Some(buffer));
        let merger = runtime
            .call_global("__jawn_audio_create_channel_merger", &[2.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(context.channel_count(merger as u32), Some(2));
        let splitter = runtime
            .call_global("__jawn_audio_create_channel_splitter", &[2.0.into()])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(context.channel_count(splitter as u32), Some(2));
        let panner = runtime
            .call_global("__jawn_audio_create_panner", &[])
            .unwrap()
            .as_f64()
            .unwrap();
        assert_eq!(
            runtime
                .call_global(
                    "__jawn_audio_panner_position",
                    &[panner.into(), 1.0.into(), 2.0.into(), 3.0.into()]
                )
                .unwrap(),
            JsValue::Bool(true)
        );
        assert_eq!(
            context.panner_position(panner as u32),
            Some((1.0, 2.0, 3.0))
        );
    }

    fn unique_audio_sink_path(tag: &str) -> std::path::PathBuf {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        std::env::temp_dir().join(format!(
            "jawn-web-audio-{}-{}-{}.raw",
            tag,
            std::process::id(),
            nanos
        ))
    }

    fn wait_for_bytes(path: &std::path::Path, want: usize) -> Vec<u8> {
        let mut bytes = Vec::new();
        for _ in 0..300 {
            bytes = std::fs::read(path).unwrap_or_default();
            if bytes.len() >= want {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        bytes
    }

    #[test]
    fn command_audio_sink_pipes_f32le_pcm_to_the_player() {
        let path = unique_audio_sink_path("sink");
        let script = format!("cat > '{}'", path.display());
        let mut sink = CommandAudioSink::new(vec![
            "sh".to_string(),
            "-c".to_string(),
            script,
        ])
        .expect("the sink player starts");
        assert!(sink.is_live());
        let block = RenderedAudio {
            sample_rate: 48_000,
            channels: 2,
            samples: vec![0.5, -0.25, 1.0, 0.0],
        };
        sink.write(&block);
        let expected = pcm_f32le_bytes(&block);
        assert_eq!(expected.len(), block.samples.len() * 4);
        assert_eq!(expected[..4], 0.5f32.to_le_bytes());
        let bytes = wait_for_bytes(&path, expected.len());
        assert_eq!(bytes, expected);
        assert_eq!(sink.blocks(), 1);
        assert_eq!(sink.total_frames(), 2);
        assert_eq!(sink.failures(), 0);
        drop(sink);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn audio_context_pumps_blocks_to_the_attached_device_sink() {
        let context = AudioContext::new(48_000);
        assert!(!context.has_device_sink());
        assert!(!context.start_output());
        assert!(context.pump_output(480).is_none());
        let path = unique_audio_sink_path("pump");
        let script = format!("cat > '{}'", path.display());
        let sink = CommandAudioSink::new(vec![
            "sh".to_string(),
            "-c".to_string(),
            script,
        ])
        .expect("the sink player starts");
        context.attach_device_sink(sink);
        assert!(context.has_device_sink());
        assert!(context.start_output());
        assert!(context.output_running());
        let oscillator = context.create_oscillator();
        let destination = context.destination();
        context.connect(oscillator, destination).unwrap();
        assert!(context.start(oscillator));
        let block = context.pump_output(480).expect("a pumped block");
        assert_eq!(block.sample_rate, 48_000);
        assert_eq!(block.channels, 2);
        assert_eq!(block.samples.len(), 960);
        assert!(block.samples.iter().any(|sample| sample.abs() > 0.01));
        assert_eq!(context.device_sink_progress(), (1, 480));
        let bytes = wait_for_bytes(&path, 480 * 2 * 4);
        assert_eq!(bytes.len(), 480 * 2 * 4);
        context.stop_output();
        assert!(!context.output_running());
        assert!(context.pump_output(480).is_none());
        drop(context);
        let _ = std::fs::remove_file(&path);
    }

    #[test]
    fn web_audio_shim_exposes_audio_context_and_device_output() {
        let context = AudioContext::new(48_000);
        let mut runtime = RecordingRuntime::new();
        context.install_host_functions(&mut runtime).unwrap();
        let shim = runtime
            .evals
            .iter()
            .find(|script| script.contains("JawnAudioContext"))
            .expect("the AudioContext shim is installed");
        assert!(shim.contains("globalThis.AudioContext"));
        assert!(shim.contains("__jawn_audio_output_start"));
        assert!(shim.contains("__jawn_audio_output_stop"));
        assert_eq!(
            runtime
                .call_global("__jawn_audio_output_available", &[])
                .unwrap(),
            JsValue::Bool(false)
        );
        assert_eq!(
            runtime.call_global("__jawn_audio_output_start", &[]).unwrap(),
            JsValue::Bool(false)
        );
        assert!(!context.output_running());
    }
}
