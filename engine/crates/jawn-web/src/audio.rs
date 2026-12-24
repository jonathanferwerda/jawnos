//! WebAudio graph core for `jawn-web` (A7).
//!
//! `AudioContext` owns a small mono audio graph: an oscillator source
//! (sine/square/sawtooth/triangle), gain nodes and the destination, with
//! `connect`/`disconnect`, `start`/`stop` and block `render(frames)`.
//! Connections reject self-loops, cycles, destination-as-source and
//! oscillator-as-destination. Host functions (`__jawn_audio_*`) and
//! `JAWNOS_WEB_AUDIO_SHIM_JS` (`jawnosWebAudio`) expose the graph to page
//! script. Stereo output duplicates the mono mix to two channels and
//! `AudioSink`/`RecordingAudioSink` plus `render_to_sink`/`present` form the
//! `jawn-audio` device boundary; scheduled automation plugs in behind this
//! seam later.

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

#[derive(Clone, Copy, Debug, PartialEq)]
enum NodeKind {
    Oscillator { waveform: Waveform, frequency: f64 },
    Gain { gain: f64 },
    Destination,
}

#[derive(Clone, Debug, PartialEq)]
struct AudioNode {
    kind: NodeKind,
    inputs: Vec<u32>,
    started: bool,
    stop_frame: Option<u64>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AudioError {
    UnknownNode(u32),
    InvalidConnection(String),
}

impl fmt::Display for AudioError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            AudioError::UnknownNode(id) => write!(f, "unknown audio node {id}"),
            AudioError::InvalidConnection(reason) => {
                write!(f, "invalid audio connection: {reason}")
            }
        }
    }
}

impl std::error::Error for AudioError {}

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

#[derive(Debug)]
struct AudioContextState {
    sample_rate: u32,
    next_id: u32,
    nodes: BTreeMap<u32, AudioNode>,
    destination: u32,
    rendered_frames: u64,
    device_blocks: usize,
    last_block: Option<RenderedAudio>,
}

/// A shareable mono WebAudio graph.
#[derive(Clone, Debug)]
pub struct AudioContext {
    inner: Arc<Mutex<AudioContextState>>,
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
                stop_frame: None,
            },
        );
        AudioContext {
            inner: Arc::new(Mutex::new(AudioContextState {
                sample_rate,
                next_id: 2,
                nodes,
                destination: 1,
                rendered_frames: 0,
                device_blocks: 0,
                last_block: None,
            })),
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
            },
        )
    }

    pub fn create_gain(&self) -> u32 {
        allocate(&mut self.lock(), NodeKind::Gain { gain: 1.0 })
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
                NodeKind::Gain { gain: current } => {
                    *current = gain.clamp(-100.0, 100.0);
                    true
                }
                _ => false,
            },
            None => false,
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
            Some(NodeKind::Oscillator { .. })
        ) {
            return Err(AudioError::InvalidConnection(
                "an oscillator has no input".to_string(),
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
        let Some(node) = state.nodes.get_mut(&id) else {
            return false;
        };
        if matches!(node.kind, NodeKind::Destination) {
            return false;
        }
        node.started = true;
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
    pub fn render_stereo(&self, frames: usize) -> Vec<f32> {
        let mono = self.render(frames);
        let mut out = Vec::with_capacity(mono.len() * 2);
        for sample in mono {
            out.push(sample);
            out.push(sample);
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

    /// Register the `__jawn_audio_*` host functions and evaluate
    /// `JAWNOS_WEB_AUDIO_SHIM_JS`.
    pub fn install_host_functions(&self, runtime: &mut dyn JsRuntime) -> Result<(), JsError> {
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_sample_rate",
            Box::new(move |_args| Ok(JsValue::Number(ctx.sample_rate() as f64))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_destination",
            Box::new(move |_args| Ok(JsValue::Number(ctx.destination() as f64))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_oscillator",
            Box::new(move |_args| Ok(JsValue::Number(ctx.create_oscillator() as f64))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_create_gain",
            Box::new(move |_args| Ok(JsValue::Number(ctx.create_gain() as f64))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_gain",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let gain = number_arg(args.get(1), "audio gain")?;
                Ok(JsValue::Bool(ctx.set_gain(id, gain)))
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_frequency",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let frequency = number_arg(args.get(1), "audio frequency")?;
                Ok(JsValue::Bool(ctx.set_frequency(id, frequency)))
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_set_waveform",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                let name = string_arg(args.get(1), "audio waveform")?;
                let waveform = Waveform::parse(&name)
                    .ok_or_else(|| JsError::new(format!("unknown audio waveform {name:?}")))?;
                Ok(JsValue::Bool(ctx.set_waveform(id, waveform)))
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_connect",
            Box::new(move |args| {
                let from = id_arg(args.first())?;
                let to = id_arg(args.get(1))?;
                ctx.connect(from, to)
                    .map_err(|error| JsError::new(error.to_string()))?;
                Ok(JsValue::Bool(true))
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_disconnect",
            Box::new(move |args| {
                let from = id_arg(args.first())?;
                let to = id_arg(args.get(1))?;
                Ok(JsValue::Bool(ctx.disconnect(from, to)))
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_start",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(ctx.start(id)))
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_stop",
            Box::new(move |args| {
                let id = id_arg(args.first())?;
                Ok(JsValue::Bool(ctx.stop(id)))
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_render",
            Box::new(move |args| {
                let frames = number_arg(args.first(), "audio render frames")?;
                if frames < 0.0 {
                    return Err(JsError::new("audio render frames must be non-negative"));
                }
                let samples = ctx.render(frames as usize);
                let text: Vec<String> =
                    samples.iter().map(|sample| format!("{sample:.6}")).collect();
                Ok(JsValue::String(format!("[{}]", text.join(","))))
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_channels",
            Box::new(move |_args| Ok(JsValue::Number(ctx.channels() as f64))),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_render_stereo",
            Box::new(move |args| {
                let frames = number_arg(args.first(), "audio render frames")?;
                if frames < 0.0 {
                    return Err(JsError::new("audio render frames must be non-negative"));
                }
                let samples = ctx.render_stereo(frames as usize);
                Ok(JsValue::String(samples_json(&samples)))
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_present",
            Box::new(move |args| {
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
            }),
        )?;
        let ctx = self.clone();
        runtime.define_host_function(
            "__jawn_audio_current_time",
            Box::new(move |_args| Ok(JsValue::Number(ctx.current_time()))),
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
    match node.kind {
        NodeKind::Oscillator {
            waveform,
            frequency,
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
            let phase = (frequency * time).fract();
            waveform.sample(phase)
        }
        NodeKind::Gain { gain } => {
            visiting.push(id);
            let sum: f64 = node
                .inputs
                .iter()
                .map(|input| sample_node(state, *input, sample_index, visiting))
                .sum();
            visiting.pop();
            sum * gain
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
          node.gain = {
            value: 1,
            setValueAtTime: function (value) {
              __jawn_audio_set_gain(node.id, Number(value));
              this.value = Number(value);
            }
          };
          return node;
        },
        createOscillator: function () {
          var node = makeNode(__jawn_audio_create_oscillator(), "oscillator");
          node.frequency = {
            value: 440,
            setValueAtTime: function (value) {
              __jawn_audio_set_frequency(node.id, Number(value));
              this.value = Number(value);
            }
          };
          node.type = "sine";
          node.setType = function (name) {
            if (__jawn_audio_set_waveform(node.id, String(name))) { this.type = String(name); }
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
})();
"#;

fn samples_json(samples: &[f32]) -> String {
    let text: Vec<String> = samples.iter().map(|sample| format!("{sample:.6}")).collect();
    format!("[{}]", text.join(","))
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
}
