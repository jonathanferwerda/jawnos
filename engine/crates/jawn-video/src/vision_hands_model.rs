//! The TensorFlow Lite hand landmarker and gesture recognizer pipeline.
//!
//! Four interpreters loaded from the configured model directory:
//!
//! - `hand_detector.tflite` — 192×192 palm detector [2016, 18] boxes + scores
//! - `hand_landmarks_detector.tflite` — 224×224 crop to 21 landmarks, handedness
//!   and world landmarks
//! - `gesture_embedder.tflite` — normalized hand/world landmarks to a 128-d
//!   embedding
//! - `canned_gesture_classifier.tflite` — embedding to eight gesture scores
//!
//! The pure math lives in `vision_hands.rs`; this file only drives the
//! interpreters and checks their tensor shapes. It is behind
//! `--features vision` so the default build never links TensorFlow Lite.

use std::path::Path;

use crate::tflite::TfliteInterpreter;
use crate::vision_hands::{
    decode_gesture, decode_hand_landmarks, decode_palm_detections, gesture_tensor_inputs,
    palm_anchors, palm_roi, remove_palm_letterbox, sample_roi, Gesture, HandResult, HAND_INPUT,
    PALM_ANCHORS, PALM_INPUT,
};
use crate::Frame;

/// The four files the hand/gesture pipeline expects in the model directory.
pub const HAND_MODEL_FILES: [&str; 4] = [
    "hand_detector.tflite",
    "hand_landmarks_detector.tflite",
    "gesture_embedder.tflite",
    "canned_gesture_classifier.tflite",
];

/// The loaded hand landmarker and gesture recognizer.
pub struct HandPipeline {
    palm: TfliteInterpreter,
    landmarks: TfliteInterpreter,
    embedder: TfliteInterpreter,
    classifier: TfliteInterpreter,
}

impl HandPipeline {
    /// Load all four models from `model_dir` with `threads` CPU threads each.
    pub fn load(model_dir: &Path, threads: i32) -> Result<Self, String> {
        let mut missing = Vec::new();
        for file in HAND_MODEL_FILES {
            if !model_dir.join(file).is_file() {
                missing.push(file);
            }
        }
        if !missing.is_empty() {
            return Err(format!(
                "the vision model directory {} is missing {} (extract the MediaPipe task bundle; docs/vision-engine.md)",
                model_dir.display(),
                missing.join(", ")
            ));
        }
        let load = |file: &str| -> Result<TfliteInterpreter, String> {
            let path = model_dir.join(file);
            TfliteInterpreter::from_file(&path, threads)
                .map_err(|error| format!("{}: {error}", path.display()))
        };
        let palm = load(HAND_MODEL_FILES[0])?;
        let landmarks = load(HAND_MODEL_FILES[1])?;
        let embedder = load(HAND_MODEL_FILES[2])?;
        let classifier = load(HAND_MODEL_FILES[3])?;
        let mut pipeline = Self {
            palm,
            landmarks,
            embedder,
            classifier,
        };
        pipeline.check_shapes()?;
        Ok(pipeline)
    }

    fn check_shapes(&mut self) -> Result<(), String> {
        check_input_dims(
            &mut self.palm,
            &[1, PALM_INPUT as i32, PALM_INPUT as i32, 3],
            "hand detector",
        )?;
        check_input_dims(
            &mut self.landmarks,
            &[1, HAND_INPUT as i32, HAND_INPUT as i32, 3],
            "hand landmark detector",
        )?;
        if self.landmarks.output_count() < 4 {
            return Err("the hand landmark model needs four outputs".to_string());
        }
        if self.embedder.input_count() < 3 {
            return Err("the gesture embedder needs three inputs".to_string());
        }
        check_input_dims(&mut self.classifier, &[1, 128], "gesture classifier")?;
        Ok(())
    }

    /// Run palm detection, hand landmarks and gesture classification on one
    /// frame. Returns up to two hands, each with its gesture label.
    pub fn detect(&mut self, frame: &Frame) -> Result<Vec<(HandResult, Gesture)>, String> {
        let (palm_input, padding) = sample_roi(frame, PALM_INPUT, PALM_INPUT, None);
        self.palm.set_input_f32(0, &palm_input)?;
        self.palm.invoke()?;
        let regressors_index = output_index(
            &self.palm,
            &[1, PALM_ANCHORS as i32, 18],
            "palm regressors",
        )?;
        let scores_index = output_index(
            &self.palm,
            &[1, PALM_ANCHORS as i32, 1],
            "palm scores",
        )?;
        let regressors = self.palm.output_f32(regressors_index)?;
        let scores = self.palm.output_f32(scores_index)?;
        let anchors = palm_anchors();
        let mut detections = decode_palm_detections(&regressors, &scores, &anchors);
        remove_palm_letterbox(&mut detections, padding);
        detections.truncate(2);

        let mut hands = Vec::with_capacity(detections.len());
        for detection in detections {
            let roi = palm_roi(&detection, frame.width(), frame.height());
            let (hand_input, crop_padding) =
                sample_roi(frame, HAND_INPUT, HAND_INPUT, Some(&roi));
            self.landmarks.set_input_f32(0, &hand_input)?;
            self.landmarks.invoke()?;

            let landmark_shape = self
                .landmarks
                .output(0)
                .map(|tensor| tensor.dims())
                .unwrap_or_default();
            if landmark_shape != vec![1, 63] {
                return Err(format!(
                    "the hand landmark model returned {landmark_shape:?} for its landmarks, expected [1, 63]"
                ));
            }
            let raw_landmarks = self.landmarks.output_f32(0)?;
            let presence = self.landmarks.output_f32(1)?.first().copied().unwrap_or(0.0);
            let handedness = self.landmarks.output_f32(2)?.first().copied().unwrap_or(0.5);
            let raw_world = self.landmarks.output_f32(3)?;
            let Some(hand) = decode_hand_landmarks(
                &raw_landmarks,
                &raw_world,
                presence,
                handedness,
                crop_padding,
                &roi,
                frame.width(),
                frame.height(),
            ) else {
                continue;
            };

            let (hand_points, world_points, right_hand) =
                gesture_tensor_inputs(&hand, frame.width(), frame.height(), 0.0);
            self.embedder.set_input_f32(0, &hand_points)?;
            self.embedder.set_input_f32(1, &[right_hand])?;
            self.embedder.set_input_f32(2, &world_points)?;
            self.embedder.invoke()?;
            let embedding = self.embedder.output_f32(0)?;
            if embedding.len() != 128 {
                return Err(format!(
                    "the gesture embedder returned {} values, expected 128",
                    embedding.len()
                ));
            }
            self.classifier.set_input_f32(0, &embedding)?;
            self.classifier.invoke()?;
            let probabilities = self.classifier.output_f32(0)?;
            let gesture = decode_gesture(&probabilities);
            hands.push((hand, gesture));
        }
        Ok(hands)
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
        return Err(format!(
            "{what} input is {dims:?}, expected {expected:?}"
        ));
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
    fn a_missing_model_directory_lists_the_expected_files() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "jawn-video-vision-models-{}-{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&dir).expect("create the test model directory");
        let error = HandPipeline::load(&dir, 1)
            .err()
            .expect("an empty model directory is refused");
        assert!(
            error.contains("hand_detector.tflite")
                && error.contains("canned_gesture_classifier.tflite"),
            "the refusal names the expected files: {error}"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }
}

