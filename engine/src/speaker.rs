//! Speaker embeddings through the sherpa-onnx C API, v2.0.3.
//!
//! Only the embedding and diarization paths are declared: create an extractor
//! or an offline diarizer for a model, feed mono f32 at a sample rate, and
//! copy the vectors or segments out before destroying them. The declarations
//! are hand-written against `sherpa-onnx/c-api/c-api.h` from that release;
//! there is no crate binding and no header at build time. The pure comparison
//! maths lives in [`crate::speaker_math`] so the default suite can test it
//! without these libraries (docs/voice-speaker.md).
//!
//! Every pointer the C API returns is owned by the library. The wrapper copies
//! the embedding out, destroys the vector, the stream and the extractor in that
//! order, and never hands a borrowed pointer to the caller.

#![allow(non_camel_case_types)]

use std::ffi::{c_char, c_float, c_int, CString};
use std::path::{Path, PathBuf};

use crate::speaker_math::SpeakerSegment;

#[repr(C)]
struct SherpaOnnxSpeakerEmbeddingExtractorConfig {
    model: *const c_char,
    num_threads: c_int,
    debug: c_int,
    provider: *const c_char,
}

#[repr(C)]
struct SherpaOnnxSpeakerEmbeddingExtractor {
    _private: [u8; 0],
}

#[repr(C)]
struct SherpaOnnxOnlineStream {
    _private: [u8; 0],
}

extern "C" {
    fn SherpaOnnxCreateSpeakerEmbeddingExtractor(
        config: *const SherpaOnnxSpeakerEmbeddingExtractorConfig,
    ) -> *const SherpaOnnxSpeakerEmbeddingExtractor;
    fn SherpaOnnxDestroySpeakerEmbeddingExtractor(
        extractor: *const SherpaOnnxSpeakerEmbeddingExtractor,
    );
    fn SherpaOnnxSpeakerEmbeddingExtractorDim(
        extractor: *const SherpaOnnxSpeakerEmbeddingExtractor,
    ) -> c_int;
    fn SherpaOnnxSpeakerEmbeddingExtractorCreateStream(
        extractor: *const SherpaOnnxSpeakerEmbeddingExtractor,
    ) -> *const SherpaOnnxOnlineStream;
    fn SherpaOnnxSpeakerEmbeddingExtractorIsReady(
        extractor: *const SherpaOnnxSpeakerEmbeddingExtractor,
        stream: *const SherpaOnnxOnlineStream,
    ) -> c_int;
    fn SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(
        extractor: *const SherpaOnnxSpeakerEmbeddingExtractor,
        stream: *const SherpaOnnxOnlineStream,
    ) -> *const c_float;
    fn SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(embedding: *const c_float);
    fn SherpaOnnxOnlineStreamAcceptWaveform(
        stream: *const SherpaOnnxOnlineStream,
        sample_rate: c_int,
        samples: *const c_float,
        n: c_int,
    );
    fn SherpaOnnxOnlineStreamInputFinished(stream: *const SherpaOnnxOnlineStream);
    fn SherpaOnnxDestroyOnlineStream(stream: *const SherpaOnnxOnlineStream);
}

/// One loaded embedding model.
pub struct Extractor {
    raw: *const SherpaOnnxSpeakerEmbeddingExtractor,
}

impl Extractor {
    /// Load `model` (one `.onnx` speaker-embedding file) on `threads` CPU
    /// threads. An unreadable model is a one-line error, not a panic.
    pub fn new(model: &Path, threads: i32) -> Result<Self, String> {
        if !model.is_file() {
            return Err(format!(
                "model {} is not a file: point --model at a sherpa-onnx speaker \
                 embedding .onnx (docs/voice-speaker.md)",
                model.display()
            ));
        }
        let model = CString::new(model.to_string_lossy().as_bytes())
            .map_err(|_| "the model path contains a NUL byte".to_string())?;
        let provider = CString::new("cpu").map_err(|_| "the provider is not a C string".to_string())?;
        let config = SherpaOnnxSpeakerEmbeddingExtractorConfig {
            model: model.as_ptr(),
            num_threads: threads.max(1),
            debug: 0,
            provider: provider.as_ptr(),
        };
        let raw = unsafe { SherpaOnnxCreateSpeakerEmbeddingExtractor(&config) };
        if raw.is_null() {
            return Err(format!(
                "sherpa-onnx could not load the speaker model {}",
                model.to_string_lossy()
            ));
        }
        Ok(Self { raw })
    }

    /// The model's embedding width. A profile must match it exactly.
    pub fn dim(&self) -> usize {
        let dim = unsafe { SherpaOnnxSpeakerEmbeddingExtractorDim(self.raw) };
        usize::try_from(dim).unwrap_or(0)
    }

    /// Compute one embedding from mono f32 at `rate`. A clip too short for the
    /// model says so; it is not silently padded into a meaningless vector.
    pub fn embedding(&self, samples: &[f32], rate: i32) -> Result<Vec<f32>, String> {
        if rate <= 0 {
            return Err(format!("the clip's sample rate {rate} is not usable"));
        }
        let n = i32::try_from(samples.len())
            .map_err(|_| "the clip is too long to embed in one pass".to_string())?;
        let stream = unsafe { SherpaOnnxSpeakerEmbeddingExtractorCreateStream(self.raw) };
        if stream.is_null() {
            return Err("sherpa-onnx could not create an embedding stream".to_string());
        }
        unsafe {
            SherpaOnnxOnlineStreamAcceptWaveform(stream, rate, samples.as_ptr(), n);
            SherpaOnnxOnlineStreamInputFinished(stream);
            if SherpaOnnxSpeakerEmbeddingExtractorIsReady(self.raw, stream) == 0 {
                SherpaOnnxDestroyOnlineStream(stream);
                return Err(format!(
                    "the clip is too short to embed ({} samples at {rate} Hz)",
                    samples.len()
                ));
            }
            let vector = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(self.raw, stream);
            if vector.is_null() {
                SherpaOnnxDestroyOnlineStream(stream);
                return Err("sherpa-onnx returned no embedding".to_string());
            }
            let dim = self.dim();
            let embedding = std::slice::from_raw_parts(vector, dim).to_vec();
            SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(vector);
            SherpaOnnxDestroyOnlineStream(stream);
            Ok(embedding)
        }
    }
}

impl Drop for Extractor {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { SherpaOnnxDestroySpeakerEmbeddingExtractor(self.raw) };
        }
    }
}

// --------------------------------------------------------------------------
// Offline speaker diarization, the same v2.0.3 C API. A multi-speaker clip is
// segmented by pyannote's model, each segment is embedded, and fast clustering
// labels local speakers. The result carries cluster ids and confidence only;
// the Perl side matches each cluster's embedding to the enrolled profiles, so
// the diarizer knows no names (docs/voice-speaker.md).
// --------------------------------------------------------------------------

#[repr(C)]
struct SherpaOnnxOfflineSpeakerSegmentationPyannoteModelConfig {
    model: *const c_char,
    window_shift_ratio: f32,
}

#[repr(C)]
struct SherpaOnnxOfflineSpeakerSegmentationModelConfig {
    pyannote: SherpaOnnxOfflineSpeakerSegmentationPyannoteModelConfig,
    num_threads: c_int,
    debug: c_int,
    provider: *const c_char,
}

#[repr(C)]
struct SherpaOnnxFastClusteringConfig {
    num_clusters: c_int,
    threshold: f32,
    compute_confidence: c_int,
}

#[repr(C)]
struct SherpaOnnxOfflineSpeakerDiarizationConfig {
    segmentation: SherpaOnnxOfflineSpeakerSegmentationModelConfig,
    embedding: SherpaOnnxSpeakerEmbeddingExtractorConfig,
    clustering: SherpaOnnxFastClusteringConfig,
    min_duration_on: f32,
    min_duration_off: f32,
}

#[repr(C)]
struct SherpaOnnxOfflineSpeakerDiarization {
    _private: [u8; 0],
}

#[repr(C)]
struct SherpaOnnxOfflineSpeakerDiarizationResult {
    _private: [u8; 0],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct SherpaOnnxOfflineSpeakerDiarizationSegment {
    start: f32,
    end: f32,
    speaker: i32,
    confidence: f32,
}

extern "C" {
    fn SherpaOnnxCreateOfflineSpeakerDiarization(
        config: *const SherpaOnnxOfflineSpeakerDiarizationConfig,
    ) -> *const SherpaOnnxOfflineSpeakerDiarization;
    fn SherpaOnnxDestroyOfflineSpeakerDiarization(
        p: *const SherpaOnnxOfflineSpeakerDiarization,
    );
    fn SherpaOnnxOfflineSpeakerDiarizationGetSampleRate(
        p: *const SherpaOnnxOfflineSpeakerDiarization,
    ) -> c_int;
    fn SherpaOnnxOfflineSpeakerDiarizationProcess(
        p: *const SherpaOnnxOfflineSpeakerDiarization,
        samples: *const c_float,
        n: c_int,
    ) -> *const SherpaOnnxOfflineSpeakerDiarizationResult;
    fn SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments(
        r: *const SherpaOnnxOfflineSpeakerDiarizationResult,
    ) -> c_int;
    fn SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime(
        r: *const SherpaOnnxOfflineSpeakerDiarizationResult,
    ) -> *const SherpaOnnxOfflineSpeakerDiarizationSegment;
    fn SherpaOnnxOfflineSpeakerDiarizationDestroySegment(
        s: *const SherpaOnnxOfflineSpeakerDiarizationSegment,
    );
    fn SherpaOnnxOfflineSpeakerDiarizationDestroyResult(
        r: *const SherpaOnnxOfflineSpeakerDiarizationResult,
    );
}

/// One diarization run's settings. The segmentation model is pyannote's
/// `.onnx`; the embedding model is the same speaker model the profiles use.
#[derive(Debug, Clone)]
pub struct DiarizationOptions {
    pub segmentation_model: PathBuf,
    pub embedding_model: PathBuf,
    pub threads: i32,
    pub num_speakers: i32,
    pub threshold: f32,
    pub compute_confidence: bool,
    pub min_duration_on: f32,
    pub min_duration_off: f32,
}

/// One timed diarization turn. `speaker` is a local cluster id, not a person.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct DiarizationSegment {
    pub start: f32,
    pub end: f32,
    pub speaker: i32,
    /// From the model in `[-1, 1]`, or `-2.0` when unavailable.
    pub confidence: f32,
}

/// One loaded offline diarizer.
pub struct Diarizer {
    raw: *const SherpaOnnxOfflineSpeakerDiarization,
}

impl Diarizer {
    pub fn new(options: &DiarizationOptions) -> Result<Self, String> {
        for (label, path) in [
            ("segmentation model", options.segmentation_model.as_path()),
            ("embedding model", options.embedding_model.as_path()),
        ] {
            if !path.is_file() {
                return Err(format!(
                    "{label} {} is not a file: point --seg-model and --model at sherpa-onnx .onnx \
                     models (docs/voice-speaker.md)",
                    path.display()
                ));
            }
        }
        let seg = CString::new(options.segmentation_model.to_string_lossy().as_bytes())
            .map_err(|_| "the segmentation model path contains a NUL byte".to_string())?;
        let embed = CString::new(options.embedding_model.to_string_lossy().as_bytes())
            .map_err(|_| "the embedding model path contains a NUL byte".to_string())?;
        let provider = CString::new("cpu")
            .map_err(|_| "the provider is not a C string".to_string())?;
        let config = SherpaOnnxOfflineSpeakerDiarizationConfig {
            segmentation: SherpaOnnxOfflineSpeakerSegmentationModelConfig {
                pyannote: SherpaOnnxOfflineSpeakerSegmentationPyannoteModelConfig {
                    model: seg.as_ptr(),
                    window_shift_ratio: 0.0,
                },
                num_threads: options.threads.max(1),
                debug: 0,
                provider: provider.as_ptr(),
            },
            embedding: SherpaOnnxSpeakerEmbeddingExtractorConfig {
                model: embed.as_ptr(),
                num_threads: options.threads.max(1),
                debug: 0,
                provider: provider.as_ptr(),
            },
            clustering: SherpaOnnxFastClusteringConfig {
                num_clusters: options.num_speakers.max(0),
                threshold: options.threshold,
                compute_confidence: if options.compute_confidence { 1 } else { 0 },
            },
            min_duration_on: options.min_duration_on.max(0.0),
            min_duration_off: options.min_duration_off.max(0.0),
        };
        let raw = unsafe { SherpaOnnxCreateOfflineSpeakerDiarization(&config) };
        if raw.is_null() {
            return Err(format!(
                "sherpa-onnx could not load the diarization models ({} and {})",
                options.segmentation_model.display(),
                options.embedding_model.display()
            ));
        }
        Ok(Self { raw })
    }

    /// The rate the diarizer accepts. A clip in another rate is refused rather
    /// than silently fed at the wrong speed.
    pub fn sample_rate(&self) -> i32 {
        unsafe { SherpaOnnxOfflineSpeakerDiarizationGetSampleRate(self.raw) }
    }

    pub fn segments(&self, samples: &[f32], rate: i32) -> Result<Vec<DiarizationSegment>, String> {
        let expected = self.sample_rate();
        if expected > 0 && rate != expected {
            return Err(format!(
                "diarization needs {expected} Hz audio, got {rate} Hz: convert the clip first \
                 (docs/voice-speaker.md)"
            ));
        }
        let n = i32::try_from(samples.len())
            .map_err(|_| "the clip is too long to diarize in one pass".to_string())?;
        let result = unsafe {
            SherpaOnnxOfflineSpeakerDiarizationProcess(self.raw, samples.as_ptr(), n)
        };
        if result.is_null() {
            return Err("sherpa-onnx diarization returned no result".to_string());
        }
        let count = unsafe { SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments(result) };
        let mut out = Vec::new();
        if count > 0 {
            let segments = unsafe {
                SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime(result)
            };
            if segments.is_null() {
                unsafe { SherpaOnnxOfflineSpeakerDiarizationDestroyResult(result) };
                return Err("sherpa-onnx diarization returned no segments".to_string());
            }
            for index in 0..usize::try_from(count).unwrap_or(0) {
                let segment = unsafe { std::ptr::read(segments.add(index)) };
                out.push(DiarizationSegment {
                    start: segment.start,
                    end: segment.end,
                    speaker: segment.speaker,
                    confidence: segment.confidence,
                });
            }
            unsafe {
                SherpaOnnxOfflineSpeakerDiarizationDestroySegment(segments);
                SherpaOnnxOfflineSpeakerDiarizationDestroyResult(result);
            }
        } else {
            unsafe { SherpaOnnxOfflineSpeakerDiarizationDestroyResult(result) };
        }
        Ok(out)
    }
}

impl Drop for Diarizer {
    fn drop(&mut self) {
        if !self.raw.is_null() {
            unsafe { SherpaOnnxDestroyOfflineSpeakerDiarization(self.raw) };
        }
    }
}

/// The diarizer's segments in the shape the pure cluster slicer takes.
pub fn segment_ranges(segments: &[DiarizationSegment]) -> Vec<SpeakerSegment> {
    segments
        .iter()
        .map(|segment| SpeakerSegment {
            start: segment.start,
            end: segment.end,
            speaker: segment.speaker,
        })
        .collect()
}
