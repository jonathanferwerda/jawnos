//! Speaker embeddings through the sherpa-onnx C API, v2.0.3.
//!
//! Only the embedding path is declared: create an extractor for one model,
//! create a stream, accept mono f32 at a sample rate, finish the input, ask
//! whether enough arrived, and copy the vector out before destroying it. The
//! declarations are hand-written against `sherpa-onnx/c-api/c-api.h` from that
//! release; there is no crate binding and no header at build time. The pure
//! comparison maths lives in [`crate::speaker_math`] so the default suite can
//! test it without these libraries (docs/voice-speaker.md).
//!
//! Every pointer the C API returns is owned by the library. The wrapper copies
//! the embedding out, destroys the vector, the stream and the extractor in that
//! order, and never hands a borrowed pointer to the caller.

#![allow(non_camel_case_types)]

use std::ffi::{c_char, c_float, c_int, CString};
use std::path::Path;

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
