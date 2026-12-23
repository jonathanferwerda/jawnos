//! The TensorFlow Lite face landmarker pipeline.
//!
//! Two interpreters loaded from the configured model directory:
//!
//! - `face_detector.tflite` — 128×128 short-range BlazeFace detector
//!   `[896, 16]` boxes/keypoints and `[896, 1]` scores
//! - `face_landmarks_detector.tflite` — 256×256 crop to 478 landmarks with
//!   iris and the face presence logit
//!
//! The pure math lives in `vision_face.rs`; this file only drives the
//! interpreters and checks their tensor shapes. It is behind `--features
//! vision` so the default build never links TensorFlow Lite.

use std::path::Path;

use crate::tflite::TfliteInterpreter;
use crate::vision_face::{
    decode_face_detections, decode_face_landmarks, face_anchors, face_roi, gaze_features,
    remove_face_letterbox, FACE_ANCHORS, FACE_INPUT, FACE_LANDMARKS, FACE_LANDMARK_INPUT,
};
use crate::vision_hands::sample_roi;
use crate::Frame;

/// The two files the face pipeline expects in the model directory.
pub const FACE_MODEL_FILES: [&str; 2] = ["face_detector.tflite", "face_landmarks_detector.tflite"];

/// The loaded face detector and face landmark model.
pub struct FacePipeline {
    detector: TfliteInterpreter,
    landmarks: TfliteInterpreter,
}

impl FacePipeline {
    /// Load both face models from `model_dir` with `threads` CPU threads each.
    pub fn load(model_dir: &Path, threads: i32) -> Result<Self, String> {
        let mut missing = Vec::new();
        for file in FACE_MODEL_FILES {
            if !model_dir.join(file).is_file() {
                missing.push(file);
            }
        }
        if !missing.is_empty() {
            return Err(format!(
                "the vision model directory {} is missing {} (extract the face landmarker task bundle; docs/vision-engine.md)",
                model_dir.display(),
                missing.join(", ")
            ));
        }
        let load = |file: &str| -> Result<TfliteInterpreter, String> {
            let path = model_dir.join(file);
            TfliteInterpreter::from_file(&path, threads)
                .map_err(|error| format!("{}: {error}", path.display()))
        };
        let detector = load(FACE_MODEL_FILES[0])?;
        let landmarks = load(FACE_MODEL_FILES[1])?;
        let mut pipeline = Self {
            detector,
            landmarks,
        };
        pipeline.check_shapes()?;
        Ok(pipeline)
    }

    fn check_shapes(&mut self) -> Result<(), String> {
        check_input_dims(
            &mut self.detector,
            &[1, FACE_INPUT as i32, FACE_INPUT as i32, 3],
            "face detector",
        )?;
        if self.detector.output_count() < 2 {
            return Err("the face detector needs two outputs".to_string());
        }
        check_input_dims(
            &mut self.landmarks,
            &[1, FACE_LANDMARK_INPUT as i32, FACE_LANDMARK_INPUT as i32, 3],
            "face landmark detector",
        )?;
        if self.landmarks.output_count() < 2 {
            return Err("the face landmark model needs two outputs".to_string());
        }
        Ok(())
    }

    /// Run face detection and face landmarks on one frame. Returns the best
    /// face, or `None` when the detector finds no face.
    pub fn detect(&mut self, frame: &Frame) -> Result<Option<crate::vision_face::FaceResult>, String> {
        let (input, padding) = sample_roi(frame, FACE_INPUT, FACE_INPUT, None);
        self.detector.set_input_f32(0, &input)?;
        self.detector.invoke()?;
        let regressors_index = output_index(
            &self.detector,
            &[1, FACE_ANCHORS as i32, 16],
            "face regressors",
        )?;
        let scores_index = output_index(
            &self.detector,
            &[1, FACE_ANCHORS as i32, 1],
            "face scores",
        )?;
        let regressors = self.detector.output_f32(regressors_index)?;
        let scores = self.detector.output_f32(scores_index)?;
        let anchors = face_anchors();
        let mut detections = decode_face_detections(&regressors, &scores, &anchors);
        remove_face_letterbox(&mut detections, padding);
        detections.truncate(1);

        for detection in detections {
            let box_rect = [
                detection.xmin,
                detection.ymin,
                detection.width,
                detection.height,
            ];
            let roi = face_roi(&detection, frame.width(), frame.height());
            let (face_input, crop_padding) =
                sample_roi(frame, FACE_LANDMARK_INPUT, FACE_LANDMARK_INPUT, Some(&roi));
            self.landmarks.set_input_f32(0, &face_input)?;
            self.landmarks.invoke()?;

            let raw = self.landmarks.output_f32(0)?;
            if raw.len() < FACE_LANDMARKS * 3 {
                return Err(format!(
                    "the face landmark model returned {} values, expected at least {}",
                    raw.len(),
                    FACE_LANDMARKS * 3
                ));
            }
            let presence_logit = self.landmarks.output_f32(1)?.first().copied().unwrap_or(-100.0);
            if let Some(mut face) = decode_face_landmarks(
                &raw,
                presence_logit,
                crop_padding,
                &roi,
                frame.width(),
                frame.height(),
                box_rect,
            ) {
                face.gaze = gaze_features(frame, &face.landmarks);
                return Ok(Some(face));
            }
        }
        Ok(None)
    }
}

fn check_input_dims(
    interpreter: &mut TfliteInterpreter,
    expected: &[i32],
    what: &str,
) -> Result<(), String> {
    if interpreter.input_count() < 1 {
        return Err(format!("{what} has no input tensor"));
    }
    let tensor = interpreter.input(0)?;
    let dims = tensor.dims();
    if dims != expected {
        return Err(format!("{what} input is {dims:?}, expected {expected:?}"));
    }
    Ok(())
}

fn output_index(
    interpreter: &TfliteInterpreter,
    expected: &[i32],
    what: &str,
) -> Result<i32, String> {
    for index in 0..interpreter.output_count() {
        if let Ok(tensor) = interpreter.output(index) {
            if tensor.dims() == expected {
                return Ok(index);
            }
        }
    }
    Err(format!(
        "the model has no {what} output with shape {expected:?}"
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn a_missing_face_model_directory_lists_the_expected_files() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "jawn-video-vision-face-models-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).expect("create the test model directory");
        let error = FacePipeline::load(&dir, 1)
            .err()
            .expect("an empty model directory is refused");
        assert!(
            error.contains("face_detector.tflite")
                && error.contains("face_landmarks_detector.tflite"),
            "the refusal names the expected files: {error}"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}
