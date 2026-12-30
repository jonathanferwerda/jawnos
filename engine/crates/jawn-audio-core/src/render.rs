//! P7 general audio (docs/studio-audio-roadmap.md): format conversion, a render
//! queue and a level meter that reports true peaks.
//!
//! The engine records and plays 48 kHz stereo 16-bit PCM takes (see [`crate::wav`]).
//! P7's "boring wins" are the offline jobs around those takes: convert a take to
//! another sample rate, channel count or sample encoding; pull its level to a
//! target with one linear gain; run a queue of those jobs; and measure a true
//! (inter-sample) peak rather than only the loudest sample.
//!
//! Everything here is pure and dependency-free so the null-device suite can
//! prove the conversion matrix and the meter without a sound card.

use std::collections::VecDeque;
use std::fmt;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use crate::wav::{soft_knee, to_i16};

/// The interpolation radius in samples for both the resampler and the
/// true-peak meter: eight taps (`-(RADIUS-1)..=RADIUS`, a Hann-windowed sinc).
const RADIUS: usize = 4;
/// True-peak oversampling factor: the meter checks three inter-sample positions
/// per sample gap (4x).
const OVERSAMPLE: usize = 4;
/// Full-scale value of 24-bit PCM's positive rail, matching `wav::to_i16`'s
/// ×32767 scaling so 16-bit and 24-bit share the same soft ceiling.
const PCM24_MAX: i32 = 8_388_607;

const PI: f32 = std::f32::consts::PI;

/// The sample encodings the render path reads and writes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Encoding {
    /// 16-bit signed PCM: what the engine records and plays.
    Pcm16,
    /// 24-bit signed PCM: a wider integer export.
    Pcm24,
    /// 32-bit IEEE float: no quantisation, the intermediate format.
    Float32,
}

impl Encoding {
    /// Bits per sample: 16, 24 or 32.
    pub fn bits(self) -> u16 {
        match self {
            Encoding::Pcm16 => 16,
            Encoding::Pcm24 => 24,
            Encoding::Float32 => 32,
        }
    }

    /// Bytes per sample: 2, 3 or 4.
    pub fn bytes(self) -> usize {
        usize::from(self.bits() / 8)
    }

    /// The WAVE `fmt ` format tag: 1 for PCM, 3 for IEEE float.
    fn format_tag(self) -> u16 {
        match self {
            Encoding::Float32 => 3,
            _ => 1,
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Encoding::Pcm16 => "pcm16",
            Encoding::Pcm24 => "pcm24",
            Encoding::Float32 => "float32",
        }
    }
}

/// A WAV stream shape: sample rate, channel count and encoding.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Format {
    pub rate: u32,
    /// 1 (mono) or 2 (stereo).
    pub channels: u16,
    pub encoding: Encoding,
}

impl Format {
    pub fn new(rate: u32, channels: u16, encoding: Encoding) -> Self {
        Format {
            rate,
            channels,
            encoding,
        }
    }

    /// Refuse a shape the engine cannot read or write.
    pub fn validate(&self) -> Result<(), RenderError> {
        if self.rate == 0 {
            return Err(RenderError::BadFormat("a format needs a non-zero sample rate"));
        }
        if self.channels != 1 && self.channels != 2 {
            return Err(RenderError::BadFormat("a format needs one or two channels"));
        }
        Ok(())
    }

    fn block_align(&self) -> u16 {
        self.channels * self.encoding.bits() / 8
    }
}

/// Decoded audio: its shape and interleaved `f32` samples in [-1, 1].
#[derive(Debug, Clone, PartialEq)]
pub struct Audio {
    pub format: Format,
    pub frames: u64,
    /// `frames * channels` interleaved samples.
    pub samples: Vec<f32>,
}

#[derive(Debug)]
pub enum RenderError {
    /// The file could not be read or written.
    Io { path: PathBuf, error: io::Error },
    /// The requested format cannot be expressed or converted.
    BadFormat(&'static str),
    /// A file is not a WAV shape this render path understands.
    Unsupported { path: PathBuf, reason: String },
    /// The header promises bytes that are not in the file.
    Truncated { path: PathBuf, reason: String },
}

impl fmt::Display for RenderError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            RenderError::Io { path, error } => {
                write!(f, "cannot access {}: {error}", path.display())
            }
            RenderError::BadFormat(reason) => f.write_str(reason),
            RenderError::Unsupported { path, reason } => {
                write!(f, "{} is not a supported WAV: {reason}", path.display())
            }
            RenderError::Truncated { path, reason } => {
                write!(f, "{} is truncated: {reason}", path.display())
            }
        }
    }
}

impl std::error::Error for RenderError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            RenderError::Io { error, .. } => Some(error),
            _ => None,
        }
    }
}

impl From<io::Error> for RenderError {
    fn from(error: io::Error) -> Self {
        RenderError::Io {
            path: PathBuf::new(),
            error,
        }
    }
}

/// A Hann-windowed sinc kernel with an optional cutoff (in source-Nyquist
/// units): `cutoff = 1` is ideal interpolation between samples; a smaller
/// cutoff band-limits a downsample before it reaches the target Nyquist.
fn kernel(x: f32, cutoff: f32) -> f32 {
    let radius = RADIUS as f32;
    if x.abs() >= radius {
        return 0.0;
    }
    let u = x * cutoff;
    let sinc = if u.abs() < 1e-6 {
        1.0
    } else {
        let p = PI * u;
        p.sin() / p
    };
    let window = 0.5 * (1.0 + (PI * x / radius).cos());
    cutoff * sinc * window
}

/// The dBFS value of a linear amplitude (`-inf` for silence).
pub fn dbfs(amplitude: f32) -> f32 {
    if amplitude <= 0.0 || amplitude.is_nan() {
        f32::NEG_INFINITY
    } else {
        20.0 * amplitude.log10()
    }
}

// ---------------------------------------------------------------------------
// True-peak meter
// ---------------------------------------------------------------------------

/// A level meter that reports the true (inter-sample) peak as well as the
/// loudest sample.
///
/// Between two samples a band-limited signal can rise above both of them — a
/// 12 kHz sine at 48 kHz sampled a quarter-turn off its crest reads 0.707 but
/// peaks at 1.0. The meter reconstructs the waveform between samples with a
/// 4x Hann-windowed sinc (three interpolated points per gap) and reports the
/// largest value it finds, alongside the largest raw sample. It carries enough
/// history between [`TruePeakMeter::push`] calls that the answer does not depend
/// on how the signal was split into blocks.
#[derive(Debug, Clone)]
pub struct TruePeakMeter {
    channels: usize,
    /// Per channel, the last `2 * RADIUS` samples seen (for interpolation
    /// context across block boundaries).
    tail: Vec<Vec<f32>>,
    sample_peak: f32,
    true_peak: f32,
    frames: u64,
}

impl TruePeakMeter {
    pub fn new(channels: u16) -> Self {
        let channels = usize::from(channels.max(1));
        TruePeakMeter {
            channels,
            tail: vec![Vec::new(); channels],
            sample_peak: 0.0,
            true_peak: 0.0,
            frames: 0,
        }
    }

    /// Feed interleaved samples at the meter's channel count.
    pub fn push(&mut self, block: &[f32]) {
        let channels = self.channels;
        let frames = block.len() / channels;
        if frames == 0 {
            return;
        }

        // Sample peak over the new frames (sanitising NaN to silence).
        for &sample in block.iter().take(frames * channels) {
            let amplitude = if sample.is_nan() { 0.0 } else { sample.abs() };
            if amplitude > self.sample_peak {
                self.sample_peak = amplitude;
            }
        }

        for channel in 0..channels {
            let new: Vec<f32> = (0..frames)
                .map(|frame| {
                    let sample = block[frame * channels + channel];
                    if sample.is_nan() {
                        0.0
                    } else {
                        sample
                    }
                })
                .collect();
            let mut signal = std::mem::take(&mut self.tail[channel]);
            let tail_len = signal.len();
            signal.extend_from_slice(&new);
            let len = signal.len();
            if len > RADIUS {
                // Evaluate every gap that has full right context. A tail of
                // 2*RADIUS keeps left context real past the previous boundary.
                let start = tail_len.saturating_sub(RADIUS);
                let last = len - 1 - RADIUS;
                for left in start..=last {
                    for step in 1..OVERSAMPLE {
                        let t = step as f32 / OVERSAMPLE as f32;
                        let value = interpolate(&signal, left, t, 1.0).abs();
                        if value > self.true_peak {
                            self.true_peak = value;
                        }
                    }
                }
            }
            let keep = (2 * RADIUS).min(signal.len());
            self.tail[channel] = signal[signal.len() - keep..].to_vec();
        }

        if self.sample_peak > self.true_peak {
            self.true_peak = self.sample_peak;
        }
        self.frames += frames as u64;
    }

    /// The loudest raw sample seen, in linear amplitude.
    pub fn sample_peak(&self) -> f32 {
        self.sample_peak
    }

    /// The largest reconstructed (inter-sample) peak, in linear amplitude.
    pub fn true_peak(&self) -> f32 {
        self.true_peak
    }

    pub fn sample_peak_dbfs(&self) -> f32 {
        dbfs(self.sample_peak)
    }

    pub fn true_peak_dbfs(&self) -> f32 {
        dbfs(self.true_peak)
    }

    /// Frames fed into the meter since it was created or reset.
    pub fn frames(&self) -> u64 {
        self.frames
    }

    /// Clear the reading and the carried history.
    pub fn reset(&mut self) {
        for tail in self.tail.iter_mut() {
            tail.clear();
        }
        self.sample_peak = 0.0;
        self.true_peak = 0.0;
        self.frames = 0;
    }
}

/// Reconstruct the band-limited value at `left + t` (`0 <= t < 1`) from `signal`,
/// with the kernel's cutoff in source-Nyquist units.
fn interpolate(signal: &[f32], left: usize, t: f32, cutoff: f32) -> f32 {
    let mut acc = 0.0f32;
    let radius = RADIUS as isize;
    let len = signal.len() as isize;
    for k in -radius..=radius {
        let position = left as isize + k;
        if position < 0 || position >= len {
            continue;
        }
        let arg = t - k as f32;
        acc += signal[position as usize] * kernel(arg, cutoff);
    }
    acc
}

/// One true-peak reading over a whole buffer.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PeakReport {
    pub sample_peak: f32,
    pub true_peak: f32,
}

impl PeakReport {
    pub fn sample_peak_dbfs(&self) -> f32 {
        dbfs(self.sample_peak)
    }

    pub fn true_peak_dbfs(&self) -> f32 {
        dbfs(self.true_peak)
    }
}

/// Measure the sample peak and the true peak of a buffer with one meter.
pub fn measure_true_peak(audio: &Audio) -> PeakReport {
    let mut meter = TruePeakMeter::new(audio.format.channels);
    meter.push(&audio.samples);
    PeakReport {
        sample_peak: meter.sample_peak(),
        true_peak: meter.true_peak(),
    }
}

// ---------------------------------------------------------------------------
// Normalisation
// ---------------------------------------------------------------------------

/// The recorded normalisation rule.
///
/// [`Normalise::TruePeakDbfs`] measures the converted signal's true peak with
/// the 4x meter and applies **one channel-linked linear gain** (never a limiter
/// or compressor) so the measured true peak lands on the target, clamped to at
/// most `0 dBFS` so a normalise never asks for clipping. A silent signal keeps
/// unity gain. Because the gain is the same on every channel, the stereo image
/// is unchanged.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Normalise {
    Off,
    TruePeakDbfs(f32),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NormaliseReport {
    pub rule: Normalise,
    pub before_true_peak: f32,
    pub gain: f32,
    pub after_true_peak: f32,
}

/// Apply `rule` to `audio` in place and report what happened.
pub fn normalise(audio: &mut Audio, rule: Normalise) -> NormaliseReport {
    let before = measure_true_peak(audio);
    match rule {
        Normalise::Off => NormaliseReport {
            rule,
            before_true_peak: before.true_peak,
            gain: 1.0,
            after_true_peak: before.true_peak,
        },
        Normalise::TruePeakDbfs(target) => {
            if before.true_peak <= 0.0 || !before.true_peak.is_finite() {
                return NormaliseReport {
                    rule,
                    before_true_peak: before.true_peak,
                    gain: 1.0,
                    after_true_peak: before.true_peak,
                };
            }
            let target = target.min(0.0);
            let target_linear = 10f32.powf(target / 20.0);
            let gain = target_linear / before.true_peak;
            for sample in audio.samples.iter_mut() {
                *sample *= gain;
            }
            let after = measure_true_peak(audio);
            NormaliseReport {
                rule,
                before_true_peak: before.true_peak,
                gain,
                after_true_peak: after.true_peak,
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Format conversion
// ---------------------------------------------------------------------------

/// Convert `audio` to `target`: channel count, then sample rate. The encoding
/// is carried on the output's [`Format`] and applied when it is written.
///
/// Channel conversion: mono to stereo duplicates the channel; stereo to mono
/// **sums** the pair, matching [`crate::wav_read::WavAudio::mono`]'s gain
/// convention (averaging would drop a centred source by 6 dB on every round
/// trip).
///
/// Rate conversion is a Hann-windowed sinc (radius 4), band-limited to the
/// target Nyquist when downsampling. The output frame count is
/// `round(frames * target_rate / source_rate)`.
pub fn convert(audio: &Audio, target: Format) -> Result<Audio, RenderError> {
    target.validate()?;
    audio.format.validate()?;
    let source = audio.format;
    let mut samples = convert_channels(&audio.samples, source.channels, target.channels);
    if source.rate != target.rate {
        samples = resample(&samples, target.channels, source.rate, target.rate);
    }
    let frames = (samples.len() / usize::from(target.channels)) as u64;
    Ok(Audio {
        format: target,
        frames,
        samples,
    })
}

fn convert_channels(input: &[f32], from: u16, to: u16) -> Vec<f32> {
    match (from, to) {
        (2, 1) => input.chunks_exact(2).map(|pair| pair[0] + pair[1]).collect(),
        (1, 2) => {
            let mut out = Vec::with_capacity(input.len() * 2);
            for &sample in input {
                out.push(sample);
                out.push(sample);
            }
            out
        }
        _ => input.to_vec(),
    }
}

fn output_frames(in_frames: u64, from_rate: u32, to_rate: u32) -> u64 {
    if in_frames == 0 {
        return 0;
    }
    let numerator = u128::from(in_frames) * u128::from(to_rate);
    let denominator = u128::from(from_rate);
    ((numerator + denominator / 2) / denominator) as u64
}

fn resample(input: &[f32], channels: u16, from_rate: u32, to_rate: u32) -> Vec<f32> {
    let channel_count = usize::from(channels);
    let in_frames = input.len() / channel_count;
    let out_frames = output_frames(in_frames as u64, from_rate, to_rate) as usize;
    if in_frames == 0 || out_frames == 0 {
        return Vec::new();
    }
    let ratio = f64::from(from_rate) / f64::from(to_rate);
    let cutoff = if to_rate < from_rate {
        to_rate as f32 / from_rate as f32
    } else {
        1.0
    };
    let mut out = vec![0.0f32; out_frames * channel_count];
    for channel in 0..channel_count {
        let signal: Vec<f32> = (0..in_frames)
            .map(|frame| input[frame * channel_count + channel])
            .collect();
        for frame in 0..out_frames {
            let position = frame as f64 * ratio;
            let left = position.floor() as isize;
            let frac = (position - left as f64) as f32;
            let mut acc = 0.0f32;
            let radius = RADIUS as isize;
            for k in -radius..=radius {
                let index = left + k;
                if index < 0 || index >= in_frames as isize {
                    continue;
                }
                let arg = frac - k as f32;
                acc += signal[index as usize] * kernel(arg, cutoff);
            }
            out[frame * channel_count + channel] = acc;
        }
    }
    out
}

// ---------------------------------------------------------------------------
// WAV read/write for the render formats
// ---------------------------------------------------------------------------

fn u16_at(bytes: &[u8], offset: usize) -> u16 {
    u16::from_le_bytes([bytes[offset], bytes[offset + 1]])
}

fn u32_at(bytes: &[u8], offset: usize) -> u32 {
    u32::from_le_bytes([
        bytes[offset],
        bytes[offset + 1],
        bytes[offset + 2],
        bytes[offset + 3],
    ])
}

/// Decode a WAV file this render path understands: 16-bit or 24-bit PCM, or
/// 32-bit float, mono or stereo, with a plain or extensible `fmt ` header.
pub fn decode_wav(path: impl AsRef<Path>) -> Result<Audio, RenderError> {
    let path = path.as_ref();
    let bytes = fs::read(path).map_err(|error| RenderError::Io {
        path: path.to_path_buf(),
        error,
    })?;
    parse_wav(&bytes, path)
}

fn parse_wav(bytes: &[u8], path: &Path) -> Result<Audio, RenderError> {
    let unsupported = |reason: String| RenderError::Unsupported {
        path: path.to_path_buf(),
        reason,
    };
    let truncated = |reason: String| RenderError::Truncated {
        path: path.to_path_buf(),
        reason,
    };

    if bytes.len() < 12 {
        return Err(truncated(format!(
            "it is {} bytes, too short for a RIFF header",
            bytes.len()
        )));
    }
    if &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err(unsupported("it does not start with RIFF/WAVE".to_string()));
    }

    let mut offset = 12usize;
    let mut format_tag: Option<u16> = None;
    let mut channels: u16 = 0;
    let mut rate: u32 = 0;
    let mut bits: u16 = 0;
    let mut extensible_tag: Option<u16> = None;
    let mut data: Option<(usize, usize)> = None;
    while offset + 8 <= bytes.len() {
        let id = &bytes[offset..offset + 4];
        let size = u32_at(bytes, offset + 4) as usize;
        let body = offset + 8;
        let end = body.checked_add(size).ok_or_else(|| {
            truncated("a chunk size overflows the file".to_string())
        })?;
        if end > bytes.len() {
            return Err(truncated(format!(
                "chunk {:?} claims {size} bytes past the end of the file",
                String::from_utf8_lossy(id)
            )));
        }
        if id == b"fmt " {
            if size < 16 {
                return Err(unsupported("the fmt chunk is shorter than 16 bytes".to_string()));
            }
            format_tag = Some(u16_at(bytes, body));
            channels = u16_at(bytes, body + 2);
            rate = u32_at(bytes, body + 4);
            bits = u16_at(bytes, body + 14);
            if format_tag == Some(0xFFFE) && size >= 40 {
                // WAVE_FORMAT_EXTENSIBLE: the real tag is the first two bytes
                // of the SubFormat GUID at offset 24 of the fmt body.
                extensible_tag = Some(u16_at(bytes, body + 24));
            }
        } else if id == b"data" {
            data = Some((body, size));
        }
        offset = end + (size & 1);
    }

    let tag = format_tag.ok_or_else(|| unsupported("it has no fmt chunk".to_string()))?;
    let (tag, _) = if tag == 0xFFFE {
        let sub = extensible_tag
            .ok_or_else(|| unsupported("an extensible header names no subformat".to_string()))?;
        (sub, true)
    } else {
        (tag, false)
    };
    let encoding = match (tag, bits) {
        (1, 16) => Encoding::Pcm16,
        (1, 24) => Encoding::Pcm24,
        (3, 32) => Encoding::Float32,
        _ => {
            return Err(unsupported(format!(
                "format tag {tag} at {bits} bits is not 16/24-bit PCM or 32-bit float"
            )))
        }
    };
    if channels != 1 && channels != 2 {
        return Err(unsupported(format!("{channels} channels is not mono or stereo")));
    }
    if rate == 0 {
        return Err(unsupported("its sample rate is zero".to_string()));
    }
    let (data_start, data_len) = data
        .ok_or_else(|| unsupported("it has no data chunk".to_string()))?;
    let bytes_per_sample = encoding.bytes();
    let frame_bytes = usize::from(channels) * bytes_per_sample;
    if data_len % frame_bytes != 0 {
        return Err(truncated(format!(
            "data length {data_len} is not a whole number of {channels}-channel frames"
        )));
    }
    let frames = (data_len / frame_bytes) as u64;
    let mut samples = Vec::with_capacity(frames as usize * usize::from(channels));
    let body = &bytes[data_start..data_start + data_len];
    match encoding {
        Encoding::Pcm16 => {
            for chunk in body.chunks_exact(2) {
                samples.push(f32::from(i16::from_le_bytes([chunk[0], chunk[1]])) / 32_768.0);
            }
        }
        Encoding::Pcm24 => {
            for chunk in body.chunks_exact(3) {
                let raw = i32::from(chunk[0])
                    | (i32::from(chunk[1]) << 8)
                    | (i32::from(chunk[2]) << 16);
                let signed = if raw & 0x80_0000 != 0 {
                    raw | !0xFF_FFFF
                } else {
                    raw
                };
                samples.push(signed as f32 / 8_388_608.0);
            }
        }
        Encoding::Float32 => {
            for chunk in body.chunks_exact(4) {
                let value = f32::from_le_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]);
                samples.push(if value.is_nan() { 0.0 } else { value });
            }
        }
    }
    Ok(Audio {
        format: Format {
            rate,
            channels,
            encoding,
        },
        frames,
        samples,
    })
}

/// Write `audio` to `path` in its [`Format`]'s encoding. 16-bit and 24-bit PCM
/// go through the same soft-ceiling knee as [`crate::wav`]; 32-bit float is
/// written unquantised.
pub fn encode_wav(path: impl AsRef<Path>, audio: &Audio) -> Result<(), RenderError> {
    let path = path.as_ref();
    let format = audio.format;
    format.validate()?;
    let channels = usize::from(format.channels);
    let expected = audio.frames as usize * channels;
    if audio.samples.len() != expected {
        return Err(RenderError::BadFormat(
            "the sample count does not match frames times channels",
        ));
    }
    let bytes_per_sample = format.encoding.bytes();
    let data_len = expected
        .checked_mul(bytes_per_sample)
        .filter(|len| *len <= u32::MAX as usize - 36)
        .ok_or(RenderError::BadFormat("the audio is too long for a WAV file"))?;
    let byte_rate = (format.rate as u64)
        .checked_mul(u64::from(format.block_align()))
        .filter(|value| *value <= u32::MAX as u64)
        .ok_or(RenderError::BadFormat("the byte rate does not fit a WAV header"))?;

    let mut out = Vec::with_capacity(44 + data_len);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&(36u32 + data_len as u32).to_le_bytes());
    out.extend_from_slice(b"WAVE");
    out.extend_from_slice(b"fmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&format.encoding.format_tag().to_le_bytes());
    out.extend_from_slice(&format.channels.to_le_bytes());
    out.extend_from_slice(&format.rate.to_le_bytes());
    out.extend_from_slice(&(byte_rate as u32).to_le_bytes());
    out.extend_from_slice(&format.block_align().to_le_bytes());
    out.extend_from_slice(&format.encoding.bits().to_le_bytes());
    out.extend_from_slice(b"data");
    out.extend_from_slice(&(data_len as u32).to_le_bytes());

    match format.encoding {
        Encoding::Pcm16 => {
            for &sample in &audio.samples {
                out.extend_from_slice(&to_i16(sample).to_le_bytes());
            }
        }
        Encoding::Pcm24 => {
            for &sample in &audio.samples {
                let shaped = soft_knee(sample) * PCM24_MAX as f32;
                let value = (shaped.round() as i32).clamp(-PCM24_MAX, PCM24_MAX);
                let bytes = value.to_le_bytes();
                out.extend_from_slice(&bytes[0..3]);
            }
        }
        Encoding::Float32 => {
            for &sample in &audio.samples {
                let value = if sample.is_nan() { 0.0 } else { sample };
                out.extend_from_slice(&value.to_le_bytes());
            }
        }
    }

    fs::write(path, out).map_err(|error| RenderError::Io {
        path: path.to_path_buf(),
        error,
    })
}

// ---------------------------------------------------------------------------
// Render queue
// ---------------------------------------------------------------------------

/// One queued render: read `input`, convert to `target`, apply `normalise`, and
/// write `output`.
#[derive(Debug, Clone)]
pub struct RenderJob {
    pub input: PathBuf,
    pub output: PathBuf,
    pub target: Format,
    pub normalise: Normalise,
}

impl RenderJob {
    pub fn new(
        input: impl Into<PathBuf>,
        output: impl Into<PathBuf>,
        target: Format,
        normalise: Normalise,
    ) -> Self {
        RenderJob {
            input: input.into(),
            output: output.into(),
            target,
            normalise,
        }
    }
}

/// What a finished job did: the shapes and the true peaks before and after.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct RenderReport {
    pub input: Format,
    pub output: Format,
    pub input_frames: u64,
    pub output_frames: u64,
    pub source_true_peak: f32,
    pub true_peak: f32,
    pub sample_peak: f32,
    pub gain: f32,
    pub normalise: Normalise,
}

/// Run one job end to end: decode, convert, normalise, encode.
pub fn render_job(job: &RenderJob) -> Result<RenderReport, RenderError> {
    let source = decode_wav(&job.input)?;
    let source_peak = measure_true_peak(&source);
    let mut converted = convert(&source, job.target)?;
    let norm = normalise(&mut converted, job.normalise);
    encode_wav(&job.output, &converted)?;
    let out_peak = measure_true_peak(&converted);
    Ok(RenderReport {
        input: source.format,
        output: converted.format,
        input_frames: source.frames,
        output_frames: converted.frames,
        source_true_peak: source_peak.true_peak,
        true_peak: out_peak.true_peak,
        sample_peak: out_peak.sample_peak,
        gain: norm.gain,
        normalise: job.normalise,
    })
}

/// A FIFO of render jobs. Jobs are accepted whether or not the engine is busy;
/// the caller drains them with [`RenderQueue::run_next`] or
/// [`RenderQueue::run_all`], and every finished report is kept in order.
#[derive(Debug, Default)]
pub struct RenderQueue {
    pending: VecDeque<(u64, RenderJob)>,
    done: Vec<(u64, RenderReport)>,
    next_id: u64,
}

impl RenderQueue {
    pub fn new() -> Self {
        RenderQueue::default()
    }

    /// Accept a job and return its id (ids start at 1).
    pub fn push(&mut self, job: RenderJob) -> u64 {
        self.next_id += 1;
        let id = self.next_id;
        self.pending.push_back((id, job));
        id
    }

    /// Jobs accepted and not yet run.
    pub fn pending(&self) -> usize {
        self.pending.len()
    }

    pub fn is_empty(&self) -> bool {
        self.pending.is_empty()
    }

    /// The reports of every job that finished, in completion order.
    pub fn reports(&self) -> &[(u64, RenderReport)] {
        &self.done
    }

    /// Run the oldest pending job, or `None` when the queue is empty.
    pub fn run_next(&mut self) -> Option<Result<(u64, RenderReport), RenderError>> {
        let (id, job) = self.pending.pop_front()?;
        let result = render_job(&job);
        if let Ok(report) = result {
            self.done.push((id, report));
            Some(Ok((id, report)))
        } else {
            Some(Err(result.err().unwrap_or(RenderError::BadFormat("render failed"))))
        }
    }

    /// Drain the queue, returning each job's result in order.
    pub fn run_all(&mut self) -> Vec<Result<(u64, RenderReport), RenderError>> {
        let mut results = Vec::with_capacity(self.pending.len());
        while let Some(result) = self.run_next() {
            results.push(result);
        }
        results
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;

    struct TempWav {
        path: PathBuf,
        name: String,
    }

    impl TempWav {
        fn new(name: &str) -> Self {
            let unique = format!(
                "jawn-audio-render-{}-{name}.wav",
                std::process::id()
            );
            let path = std::env::temp_dir().join(&unique);
            let _ = fs::remove_file(&path);
            TempWav {
                path,
                name: name.to_string(),
            }
        }

        fn path(&self) -> &Path {
            &self.path
        }
    }

    impl Drop for TempWav {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.path);
            let _ = self.name.len();
        }
    }

    fn sine(rate: u32, channels: u16, frames: u64, hz: f32, amplitude: f32) -> Audio {
        let channel_count = usize::from(channels);
        let mut samples = Vec::with_capacity(frames as usize * channel_count);
        for frame in 0..frames {
            let phase = 2.0 * std::f32::consts::PI * hz * frame as f32 / rate as f32;
            let value = amplitude * phase.sin();
            for _ in 0..channel_count {
                samples.push(value);
            }
        }
        Audio {
            format: Format::new(rate, channels, Encoding::Pcm16),
            frames,
            samples,
        }
    }

    /// A 12 kHz sine at 48 kHz sampled a quarter-turn off its crest: every
    /// sample is ±0.707·A but the band-limited waveform reaches A between them.
    fn inter_sample_peak_signal(frames: usize) -> Vec<f32> {
        (0..frames)
            .map(|n| {
                let phase = 2.0 * std::f32::consts::PI * 12_000.0 * n as f32 / 48_000.0
                    + std::f32::consts::PI / 4.0;
                phase.sin()
            })
            .collect()
    }

    #[test]
    fn the_meter_reports_a_true_peak_above_the_sample_peak() {
        let signal = inter_sample_peak_signal(4800);
        let mut meter = TruePeakMeter::new(1);
        meter.push(&signal);
        let sample = meter.sample_peak();
        let true_peak = meter.true_peak();
        // Samples are 1/√2 ≈ 0.707; the crest is 1.0. Allow a few percent for
        // the finite interpolation kernel.
        assert!(
            (sample - std::f32::consts::FRAC_1_SQRT_2).abs() < 0.01,
            "sample peak {sample} should be ~0.707"
        );
        assert!(
            (true_peak - 1.0).abs() < 0.05,
            "true peak {true_peak} should be ~1.0"
        );
        assert!(true_peak > sample + 0.2, "true peak must clear the sample peak");
        assert_eq!(meter.frames(), signal.len() as u64);
        assert!((meter.true_peak_dbfs() - 0.0).abs() < 0.5);
    }

    #[test]
    fn a_quiet_sine_measures_its_amplitude_as_the_true_peak() {
        let audio = sine(48_000, 1, 4800, 440.0, 0.25);
        let peak = measure_true_peak(&audio);
        assert!((peak.sample_peak - 0.25).abs() < 0.01, "sample {}", peak.sample_peak);
        assert!((peak.true_peak - 0.25).abs() < 0.02, "true {}", peak.true_peak);
        assert!((peak.true_peak_dbfs() - (-12.04)).abs() < 0.5);
    }

    #[test]
    fn the_meter_is_independent_of_block_splitting() {
        let signal = inter_sample_peak_signal(4096);
        let mut whole = TruePeakMeter::new(1);
        whole.push(&signal);

        let mut chunked = TruePeakMeter::new(1);
        for chunk in signal.chunks(37) {
            chunked.push(chunk);
        }
        assert_eq!(whole.sample_peak(), chunked.sample_peak());
        assert_eq!(whole.true_peak(), chunked.true_peak());
        assert_eq!(whole.frames(), chunked.frames());
    }

    #[test]
    fn the_meter_reads_stereo_channels_independently() {
        let mut block = vec![0.0f32; 64 * 2];
        // left quiet, right loud
        for frame in 0..64 {
            block[frame * 2] = 0.1;
            block[frame * 2 + 1] = -0.8;
        }
        let mut meter = TruePeakMeter::new(2);
        meter.push(&block);
        assert!((meter.sample_peak() - 0.8).abs() < 1e-6);
        meter.reset();
        assert_eq!(meter.sample_peak(), 0.0);
        assert_eq!(meter.frames(), 0);
    }

    #[test]
    fn silence_has_no_true_peak_and_normalises_to_unity_gain() {
        let mut audio = Audio {
            format: Format::new(48_000, 1, Encoding::Pcm16),
            frames: 1000,
            samples: vec![0.0; 1000],
        };
        let report = normalise(&mut audio, Normalise::TruePeakDbfs(-1.0));
        assert_eq!(report.gain, 1.0);
        assert_eq!(report.after_true_peak, 0.0);
    }

    #[test]
    fn normalise_pulls_a_sine_to_the_true_peak_target() {
        let mut audio = sine(48_000, 1, 4800, 440.0, 0.25);
        let report = normalise(&mut audio, Normalise::TruePeakDbfs(-6.0));
        // -6 dBFS is 0.5012 linear.
        assert!((report.gain - 2.004).abs() < 0.05, "gain {}", report.gain);
        assert!(
            (report.after_true_peak - 0.5012).abs() < 0.02,
            "after {}",
            report.after_true_peak
        );
    }

    #[test]
    fn normalise_never_asks_to_boost_above_full_scale() {
        let mut audio = sine(48_000, 1, 4800, 440.0, 0.1);
        let report = normalise(&mut audio, Normalise::TruePeakDbfs(6.0));
        // A positive target is clamped to 0 dBFS.
        assert!(report.after_true_peak <= 1.001, "after {}", report.after_true_peak);
        assert!((report.after_true_peak - 1.0).abs() < 0.03);
    }

    #[test]
    fn channel_conversion_duplicates_mono_and_sums_stereo() {
        let mono = Audio {
            format: Format::new(48_000, 1, Encoding::Pcm16),
            frames: 2,
            samples: vec![0.25, -0.5],
        };
        let stereo = convert(&mono, Format::new(48_000, 2, Encoding::Pcm16)).expect("to stereo");
        assert_eq!(stereo.samples, vec![0.25, 0.25, -0.5, -0.5]);

        let stereo_back = convert(&stereo, Format::new(48_000, 1, Encoding::Pcm16)).expect("to mono");
        assert!((stereo_back.samples[0] - 0.5).abs() < 1e-6);
        assert!((stereo_back.samples[1] + 1.0).abs() < 1e-6);
    }

    #[test]
    fn the_conversion_matrix_keeps_the_signal_shape_and_level() {
        let rates = [44_100u32, 48_000u32];
        let channels = [1u16, 2u16];
        let encodings = [Encoding::Pcm16, Encoding::Pcm24, Encoding::Float32];
        for &from_rate in &rates {
            for &from_channels in &channels {
                for &from_encoding in &encodings {
                    let source = sine(from_rate, from_channels, u64::from(from_rate) / 10, 440.0, 0.4);
                    let source = Audio {
                        format: Format::new(from_rate, from_channels, from_encoding),
                        ..source
                    };
                    for &to_rate in &rates {
                        for &to_channels in &channels {
                            for &to_encoding in &encodings {
                                let target = Format::new(to_rate, to_channels, to_encoding);
                                let out = convert(&source, target).expect("convert");
                                assert_eq!(out.format, target);
                                let expected_frames =
                                    output_frames(source.frames, from_rate, to_rate);
                                assert_eq!(out.frames, expected_frames);
                                assert_eq!(
                                    out.samples.len(),
                                    out.frames as usize * usize::from(to_channels)
                                );
                                let gain = if from_channels == 2 && to_channels == 1 {
                                    2.0
                                } else {
                                    1.0
                                };
                                let peak = measure_true_peak(&out);
                                let expected = 0.4 * gain;
                                assert!(
                                    (peak.true_peak - expected).abs() < 0.05 * expected + 0.01,
                                    "from {from_rate}/{from_channels}/{from_encoding:?} \
                                     to {to_rate}/{to_channels}/{to_encoding:?}: \
                                     peak {} expected {}",
                                    peak.true_peak,
                                    expected
                                );
                            }
                        }
                    }
                }
            }
        }
    }

    #[test]
    fn every_encoding_round_trips_through_a_wav_file() {
        for &encoding in &[Encoding::Pcm16, Encoding::Pcm24, Encoding::Float32] {
            for &channels in &[1u16, 2u16] {
                let temp = TempWav::new(&format!("rt-{}-{channels}", encoding.name()));
                let audio = Audio {
                    format: Format::new(48_000, channels, encoding),
                    ..sine(48_000, channels, 2400, 440.0, 0.5)
                };
                encode_wav(temp.path(), &audio).expect("encode");
                let decoded = decode_wav(temp.path()).expect("decode");
                assert_eq!(decoded.format, audio.format);
                assert_eq!(decoded.frames, audio.frames);
                let tolerance = if encoding == Encoding::Pcm16 { 2e-4 } else if encoding == Encoding::Pcm24 {
                    1e-5
                } else {
                    0.0
                };
                for (index, (left, right)) in
                    audio.samples.iter().zip(decoded.samples.iter()).enumerate()
                {
                    assert!(
                        (left - right).abs() <= tolerance,
                        "{} sample {index}: {} vs {}",
                        encoding.name(),
                        left,
                        right
                    );
                }
            }
        }
    }

    #[test]
    fn the_render_queue_converts_normalises_and_reports_true_peaks() {
        let input = TempWav::new("queue-in");
        let output = TempWav::new("queue-out");
        let source = sine(44_100, 2, 22_050, 1000.0, 0.1);
        let source = Audio {
            format: Format::new(44_100, 2, Encoding::Pcm24),
            ..source
        };
        encode_wav(input.path(), &source).expect("write input");

        let target = Format::new(48_000, 1, Encoding::Float32);
        let mut queue = RenderQueue::new();
        let id = queue.push(RenderJob::new(
            input.path(),
            output.path(),
            target,
            Normalise::TruePeakDbfs(-3.0),
        ));
        assert_eq!(id, 1);
        assert_eq!(queue.pending(), 1);

        let results = queue.run_all();
        assert_eq!(results.len(), 1);
        let (done_id, report) = results[0].as_ref().expect("render ok");
        assert_eq!(*done_id, 1);
        assert_eq!(queue.pending(), 0);
        assert_eq!(queue.reports().len(), 1);
        assert_eq!(report.input, source.format);
        assert_eq!(report.output, target);
        assert_eq!(report.input_frames, source.frames);
        assert_eq!(report.output_frames, 48_000 / 2, "half a second at 48 kHz");
        // -3 dBFS is 0.7079 linear; the true peak lands within a few percent.
        assert!(
            (report.true_peak - 0.708).abs() < 0.03,
            "true peak {}",
            report.true_peak
        );
        assert!(report.true_peak >= report.sample_peak);

        let written = decode_wav(output.path()).expect("decode output");
        assert_eq!(written.format, target);
        assert_eq!(written.frames, 24_000);
    }

    #[test]
    fn a_queue_job_for_a_missing_file_reports_an_error_and_keeps_going() {
        let input = TempWav::new("missing-in");
        let output = TempWav::new("missing-out");
        let mut queue = RenderQueue::new();
        queue.push(RenderJob::new(
            input.path(),
            output.path(),
            Format::new(48_000, 1, Encoding::Pcm16),
            Normalise::Off,
        ));
        let results = queue.run_all();
        assert_eq!(results.len(), 1);
        assert!(results[0].is_err());
        assert!(queue.is_empty());
        assert!(queue.reports().is_empty());
    }
}
