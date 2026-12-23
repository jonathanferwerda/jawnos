//! Pure geometry and postprocessing for the MediaPipe hand/gesture models.
//!
//! Nothing here links TensorFlow Lite or touches a file: the palm-detector
//! anchors, detection decode, weighted NMS, letterbox removal, rotated ROI
//! sampling, landmark projection and gesture-embedder normalization are plain
//! Rust so the default build can test the contracts without a model. The
//! feature-gated model pipeline (`vision_hands_model.rs`) calls these functions
//! around the four TFLite interpreters.
//!
//! The formulas follow MediaPipe's calculators for the canonical
//! `hand_detector.tflite`, `hand_landmarks_detector.tflite`,
//! `gesture_embedder.tflite` and `canned_gesture_classifier.tflite` models
//! (docs/vision-engine.md).

use crate::Frame;

/// The palm detector's 192×192 input.
pub const PALM_INPUT: u32 = 192;
/// The hand landmark model's 224×224 input.
pub const HAND_INPUT: u32 = 224;
/// Landmarks per hand.
pub const HAND_LANDMARKS: usize = 21;
/// Anchors the palm detector outputs (24×24×2 + 12×12×6).
pub const PALM_ANCHORS: usize = 2016;
/// The canned gesture classifier's labels, in its metadata order.
pub const GESTURE_LABELS: [&str; 8] = [
    "None",
    "Closed_Fist",
    "Open_Palm",
    "Pointing_Up",
    "Thumb_Down",
    "Thumb_Up",
    "Victory",
    "ILoveYou",
];

/// A rectangle in normalized image coordinates.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct NormalizedRect {
    pub x_center: f32,
    pub y_center: f32,
    pub width: f32,
    pub height: f32,
    pub rotation: f32,
}

/// A rectangle in source pixel coordinates.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct RotatedRect {
    pub center_x: f32,
    pub center_y: f32,
    pub width: f32,
    pub height: f32,
    pub rotation: f32,
}

/// One palm-detector anchor in normalized input coordinates.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Anchor {
    pub x_center: f32,
    pub y_center: f32,
    pub w: f32,
    pub h: f32,
}

/// One decoded palm detection, relative to the input frame.
#[derive(Clone, Debug, PartialEq)]
pub struct PalmDetection {
    pub score: f32,
    pub xmin: f32,
    pub ymin: f32,
    pub width: f32,
    pub height: f32,
    pub keypoints: [[f32; 2]; 7],
}

/// One hand's landmarks and gesture classification.
#[derive(Clone, Debug, PartialEq)]
pub struct HandResult {
    /// Full-image normalized landmarks (x/y in 0..1, z as the model's scaled z).
    pub landmarks: Vec<[f32; 3]>,
    /// World landmarks in the model's metric coordinates, rotated by the hand ROI.
    pub world_landmarks: Vec<[f32; 3]>,
    /// Hand presence probability from the landmark model.
    pub presence: f32,
    /// Probability that the hand is a right hand.
    pub right_hand: f32,
}

/// A classified gesture label and its score.
#[derive(Clone, Debug, PartialEq)]
pub struct Gesture {
    pub label: &'static str,
    pub score: f32,
}

/// The SSD anchors MediaPipe's short-range face/palm detectors emit for a
/// square `input` of `capacity` anchors. Strides 8, 16, 16, 16 with two
/// anchors per cell (aspect ratio 1 and the interpolated scale), fixed anchor
/// width/height 1.0, offset 0.5.
pub(crate) fn ssd_anchors(input: u32, capacity: usize) -> Vec<Anchor> {
    const STRIDES: [u32; 4] = [8, 16, 16, 16];
    const MIN_SCALE: f32 = 0.1484375;
    const MAX_SCALE: f32 = 0.75;
    const NUM_LAYERS: usize = 4;
    let scale_at = |index: usize| -> f32 {
        MIN_SCALE + (MAX_SCALE - MIN_SCALE) * index as f32 / (STRIDES.len() - 1) as f32
    };
    let mut anchors = Vec::with_capacity(capacity);
    let mut layer_id = 0usize;
    while layer_id < NUM_LAYERS {
        let mut scales = Vec::new();
        let mut last_same = layer_id;
        while last_same < STRIDES.len() && STRIDES[last_same] == STRIDES[layer_id] {
            let scale = scale_at(last_same);
            // aspect_ratios is [1.0], then one interpolated-scale anchor.
            scales.push(scale);
            let next = if last_same == STRIDES.len() - 1 {
                1.0
            } else {
                scale_at(last_same + 1)
            };
            scales.push((scale * next).sqrt());
            last_same += 1;
        }
        let stride = STRIDES[layer_id] as f32;
        let fw = (input as f32 / stride).ceil();
        let fh = (input as f32 / stride).ceil();
        for y in 0..fh as u32 {
            for x in 0..fw as u32 {
                for _ in &scales {
                    anchors.push(Anchor {
                        x_center: (x as f32 + 0.5) / fw,
                        y_center: (y as f32 + 0.5) / fh,
                        w: 1.0,
                        h: 1.0,
                    });
                }
            }
        }
        layer_id = last_same;
    }
    anchors
}

/// The 2016 SSD anchors of the palm detector, in model output order.
pub fn palm_anchors() -> Vec<Anchor> {
    ssd_anchors(PALM_INPUT, PALM_ANCHORS)
}

/// Sigmoid with the model's score clipping.
fn palm_score(raw: f32) -> f32 {
    if !raw.is_finite() {
        return 0.0;
    }
    let clipped = raw.clamp(-100.0, 100.0);
    1.0 / (1.0 + (-clipped).exp())
}

/// Decode the palm detector's `[2016, 18]` boxes and `[2016, 1]` scores into
/// weighted-NMS detections in the letterboxed input's normalized coordinates.
pub fn decode_palm_detections(
    regressors: &[f32],
    scores: &[f32],
    anchors: &[Anchor],
) -> Vec<PalmDetection> {
    let boxes = anchors
        .len()
        .min(regressors.len() / 18)
        .min(scores.len());
    let mut detections = Vec::new();
    for i in 0..boxes {
        let score = palm_score(scores[i]);
        if score < 0.5 {
            continue;
        }
        let offset = i * 18;
        let anchor = &anchors[i];
        let x_center = regressors[offset] / PALM_INPUT as f32 * anchor.w + anchor.x_center;
        let y_center = regressors[offset + 1] / PALM_INPUT as f32 * anchor.h + anchor.y_center;
        let width = regressors[offset + 2] / PALM_INPUT as f32 * anchor.w;
        let height = regressors[offset + 3] / PALM_INPUT as f32 * anchor.h;
        if !x_center.is_finite()
            || !y_center.is_finite()
            || !width.is_finite()
            || !height.is_finite()
            || width <= 0.0
            || height <= 0.0
        {
            continue;
        }
        let mut keypoints = [[0.0f32; 2]; 7];
        for (k, keypoint) in keypoints.iter_mut().enumerate() {
            let kx = regressors[offset + 4 + k * 2] / PALM_INPUT as f32 * anchor.w + anchor.x_center;
            let ky = regressors[offset + 5 + k * 2] / PALM_INPUT as f32 * anchor.h + anchor.y_center;
            *keypoint = [kx, ky];
        }
        detections.push(PalmDetection {
            score,
            xmin: x_center - width / 2.0,
            ymin: y_center - height / 2.0,
            width,
            height,
            keypoints,
        });
    }
    weighted_nms(detections)
}

fn iou(a: &PalmDetection, b: &PalmDetection) -> f32 {
    let ax2 = a.xmin + a.width;
    let ay2 = a.ymin + a.height;
    let bx2 = b.xmin + b.width;
    let by2 = b.ymin + b.height;
    let ix1 = a.xmin.max(b.xmin);
    let iy1 = a.ymin.max(b.ymin);
    let ix2 = ax2.min(bx2);
    let iy2 = ay2.min(by2);
    let iw = (ix2 - ix1).max(0.0);
    let ih = (iy2 - iy1).max(0.0);
    let intersection = iw * ih;
    if intersection <= 0.0 {
        return 0.0;
    }
    let union = a.width * a.height + b.width * b.height - intersection;
    if union > 0.0 {
        intersection / union
    } else {
        0.0
    }
}

fn weighted_average(candidates: &[PalmDetection]) -> PalmDetection {
    if candidates.len() == 1 {
        return candidates[0].clone();
    }
    let total: f32 = candidates.iter().map(|d| d.score).sum();
    if total <= 0.0 {
        return candidates[0].clone();
    }
    let mut xmin = 0.0;
    let mut ymin = 0.0;
    let mut xmax = 0.0;
    let mut ymax = 0.0;
    let mut keypoints = [[0.0f32; 2]; 7];
    for candidate in candidates {
        let weight = candidate.score;
        xmin += candidate.xmin * weight;
        ymin += candidate.ymin * weight;
        xmax += (candidate.xmin + candidate.width) * weight;
        ymax += (candidate.ymin + candidate.height) * weight;
        for (slot, point) in keypoints.iter_mut().zip(candidate.keypoints) {
            slot[0] += point[0] * weight;
            slot[1] += point[1] * weight;
        }
    }
    let mut out = candidates[0].clone();
    out.xmin = xmin / total;
    out.ymin = ymin / total;
    out.width = xmax / total - out.xmin;
    out.height = ymax / total - out.ymin;
    for point in &mut keypoints {
        point[0] /= total;
        point[1] /= total;
    }
    out.keypoints = keypoints;
    out
}

/// MediaPipe's weighted NMS: for each highest-scoring box, average the boxes
/// whose intersection-over-union with it exceeds 0.3.
fn weighted_nms(mut detections: Vec<PalmDetection>) -> Vec<PalmDetection> {
    detections.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap_or(std::cmp::Ordering::Equal));
    let mut out = Vec::new();
    while !detections.is_empty() {
        let top = detections.remove(0);
        let mut candidates = vec![top.clone()];
        let mut remaining = Vec::new();
        for detection in detections {
            if iou(&detection, &top) > 0.3 {
                candidates.push(detection);
            } else {
                remaining.push(detection);
            }
        }
        out.push(weighted_average(&candidates));
        detections = remaining;
    }
    out
}

/// Undo the whole-frame letterbox padding on palm detections.
pub fn remove_palm_letterbox(detections: &mut [PalmDetection], padding: [f32; 4]) {
    let left = padding[0];
    let top = padding[1];
    let sx = 1.0 - padding[0] - padding[2];
    let sy = 1.0 - padding[1] - padding[3];
    if sx <= 0.0 || sy <= 0.0 {
        return;
    }
    for detection in detections {
        detection.xmin = (detection.xmin - left) / sx;
        detection.ymin = (detection.ymin - top) / sy;
        detection.width /= sx;
        detection.height /= sy;
        for point in &mut detection.keypoints {
            point[0] = (point[0] - left) / sx;
            point[1] = (point[1] - top) / sy;
        }
    }
}

pub(crate) fn normalize_radians(angle: f32) -> f32 {
    angle - 2.0 * std::f32::consts::PI * ((angle - (-std::f32::consts::PI)) / (2.0 * std::f32::consts::PI)).floor()
}

pub(crate) fn transform_normalized_rect(
    mut rect: NormalizedRect,
    image_w: u32,
    image_h: u32,
    scale_x: f32,
    scale_y: f32,
    shift_x: f32,
    shift_y: f32,
    square_long: bool,
) -> NormalizedRect {
    let width = rect.width;
    let height = rect.height;
    let rotation = rect.rotation;
    if rotation == 0.0 {
        rect.x_center += width * shift_x;
        rect.y_center += height * shift_y;
    } else {
        let c = rotation.cos();
        let s = rotation.sin();
        let x_shift = width * shift_x * c - height * shift_y * s;
        let y_shift = width * shift_x * s + height * shift_y * c;
        rect.x_center += x_shift;
        rect.y_center += y_shift;
    }
    if square_long {
        let long_side = (width * image_w as f32).max(height * image_h as f32);
        rect.width = long_side / image_w as f32;
        rect.height = long_side / image_h as f32;
    } else {
        rect.width = width;
        rect.height = height;
    }
    rect.width *= scale_x;
    rect.height *= scale_y;
    rect
}

/// Turn one palm detection into the hand-landmark ROI (MediaPipe's
/// `PalmDetectionDetectionToRoi`: rotation from wrist→middle MCP keypoints,
/// then scale 2.6, shift y -0.5, square on the long side).
pub fn palm_roi(detection: &PalmDetection, image_w: u32, image_h: u32) -> NormalizedRect {
    let x_center = detection.xmin + detection.width / 2.0;
    let y_center = detection.ymin + detection.height / 2.0;
    let x0 = detection.keypoints[0][0] * image_w as f32;
    let y0 = detection.keypoints[0][1] * image_h as f32;
    let x1 = detection.keypoints[2][0] * image_w as f32;
    let y1 = detection.keypoints[2][1] * image_h as f32;
    let rotation = normalize_radians(
        std::f32::consts::FRAC_PI_2 - (-(y1 - y0)).atan2(x1 - x0),
    );
    transform_normalized_rect(
        NormalizedRect {
            x_center,
            y_center,
            width: detection.width,
            height: detection.height,
            rotation,
        },
        image_w,
        image_h,
        2.6,
        2.6,
        0.0,
        -0.5,
        true,
    )
}

/// MediaPipe's `PadRoi`: expand a rotated ROI to the tensor's aspect ratio and
/// return the letterbox padding `[left, top, right, bottom]`.
fn pad_roi(tensor_w: u32, tensor_h: u32, keep_aspect: bool, roi: &mut RotatedRect) -> [f32; 4] {
    if !keep_aspect {
        return [0.0; 4];
    }
    let tensor_ar = tensor_h as f32 / tensor_w as f32;
    let roi_ar = roi.height / roi.width;
    let mut horizontal = 0.0;
    let mut vertical = 0.0;
    if tensor_ar > roi_ar {
        let new_width = roi.width;
        let new_height = roi.width * tensor_ar;
        vertical = (1.0 - roi_ar / tensor_ar) / 2.0;
        let _ = new_height;
        roi.height = new_height;
        roi.width = new_width;
    } else {
        let new_width = roi.height / tensor_ar;
        let new_height = roi.height;
        horizontal = (1.0 - tensor_ar / roi_ar) / 2.0;
        roi.width = new_width;
        roi.height = new_height;
    }
    [horizontal, vertical, horizontal, vertical]
}

/// MediaPipe's `GetRotatedSubRectToRectTransformMatrix`, with no horizontal flip.
pub(crate) fn transform_matrix(roi: &RotatedRect, frame_w: f32, frame_h: f32) -> [f32; 16] {
    let a = roi.width;
    let b = roi.height;
    let c = roi.rotation.cos();
    let d = roi.rotation.sin();
    let e = roi.center_x;
    let f = roi.center_y;
    let g = 1.0 / frame_w;
    let h = 1.0 / frame_h;
    let mut m = [0.0f32; 16];
    m[0] = a * c * g;
    m[1] = -b * d * g;
    m[2] = 0.0;
    m[3] = (-0.5 * a * c + 0.5 * b * d + e) * g;
    m[4] = a * d * h;
    m[5] = b * c * h;
    m[6] = 0.0;
    m[7] = (-0.5 * b * c - 0.5 * a * d + f) * h;
    m[8] = 0.0;
    m[9] = 0.0;
    m[10] = a * g;
    m[11] = 0.0;
    m[12] = 0.0;
    m[13] = 0.0;
    m[14] = 0.0;
    m[15] = 1.0;
    m
}

/// Sample a frame (or a rotated ROI of it) into a `[1, h, w, 3]` float tensor
/// normalized to 0..1, with zero border and letterbox padding. Returns the
/// tensor data and the `[left, top, right, bottom]` padding.
pub fn sample_roi(
    frame: &Frame,
    out_w: u32,
    out_h: u32,
    rect: Option<&NormalizedRect>,
) -> (Vec<f32>, [f32; 4]) {
    let fw = frame.width().max(1) as f32;
    let fh = frame.height().max(1) as f32;
    let mut roi = match rect {
        Some(rect) => RotatedRect {
            center_x: rect.x_center * fw,
            center_y: rect.y_center * fh,
            width: rect.width * fw,
            height: rect.height * fh,
            rotation: rect.rotation,
        },
        None => RotatedRect {
            center_x: 0.5 * fw,
            center_y: 0.5 * fh,
            width: fw,
            height: fh,
            rotation: 0.0,
        },
    };
    let padding = pad_roi(out_w, out_h, true, &mut roi);
    let matrix = transform_matrix(&roi, fw, fh);
    let mut data = vec![0.0f32; (out_w * out_h * 3) as usize];
    // The output-to-image mapping is affine, so the source coordinate advances
    // by a constant step per output column and row. Hoisting the matrix terms
    // keeps the inner loop to two adds per pixel and reads the frame's rows
    // directly instead of a checked `pixel` lookup per tap.
    let out_wf = out_w as f32;
    let out_hf = out_h as f32;
    let step_x = matrix[0] * fw / out_wf;
    let step_y = matrix[4] * fh / out_wf;
    let row_step_x = matrix[1] * fw / out_hf;
    let row_step_y = matrix[5] * fh / out_hf;
    let base_x = (0.5 / out_wf) * matrix[0] * fw
        + (0.5 / out_hf) * matrix[1] * fw
        + matrix[3] * fw
        - 0.5;
    let base_y = (0.5 / out_wf) * matrix[4] * fh
        + (0.5 / out_hf) * matrix[5] * fh
        + matrix[7] * fh
        - 0.5;
    let source = frame.data();
    let stride = frame.stride();
    let width = frame.width() as i32;
    let height = frame.height() as i32;
    let mut index = 0usize;
    for ty in 0..out_h {
        let mut sx = base_x + ty as f32 * row_step_x;
        let mut sy = base_y + ty as f32 * row_step_y;
        for _ in 0..out_w {
            let [r, g, b] = sample_bilinear(source, stride, width, height, sx, sy);
            data[index] = r / 255.0;
            data[index + 1] = g / 255.0;
            data[index + 2] = b / 255.0;
            index += 3;
            sx += step_x;
            sy += step_y;
        }
    }
    (data, padding)
}

/// Bilinear sample of the RGBA frame at `sx, sy`, with taps outside the picture
/// contributing zero (the same zero border as the letterbox).
#[inline(always)]
fn sample_bilinear(
    source: &[u8],
    stride: usize,
    width: i32,
    height: i32,
    sx: f32,
    sy: f32,
) -> [f32; 3] {
    let x0 = sx.floor() as i32;
    let y0 = sy.floor() as i32;
    let fx = sx - x0 as f32;
    let fy = sy - y0 as f32;
    let wx0 = 1.0 - fx;
    let wy0 = 1.0 - fy;
    let mut out = [0.0f32; 3];
    let x1 = x0 + 1;
    let y1 = y0 + 1;
    for (py, wy) in [(y0, wy0), (y1, fy)] {
        if py < 0 || py >= height || wy <= 0.0 {
            continue;
        }
        let base = py as usize * stride;
        for (px, wx) in [(x0, wx0), (x1, fx)] {
            if px < 0 || px >= width || wx <= 0.0 {
                continue;
            }
            let weight = wx * wy;
            let offset = base + px as usize * crate::BYTES_PER_PIXEL;
            out[0] += source[offset] as f32 * weight;
            out[1] += source[offset + 1] as f32 * weight;
            out[2] += source[offset + 2] as f32 * weight;
        }
    }
    out
}

/// Turn one hand's decoded landmarks back into the next frame's hand ROI.
///
/// Between palm detections the landmark model tracks the hand through the
/// previous landmarks' bounding box: expanded 2×, squared on the long side and
/// rotated from the wrist to the middle MCP like [`palm_roi`]. Nothing here
/// links the models, so the geometry stays testable without a model.
pub fn hand_landmark_roi(
    hand: &HandResult,
    image_w: u32,
    image_h: u32,
) -> Option<NormalizedRect> {
    if hand.landmarks.len() < HAND_LANDMARKS {
        return None;
    }
    let w = image_w.max(1) as f32;
    let h = image_h.max(1) as f32;
    let mut min_x = f32::MAX;
    let mut max_x = f32::MIN;
    let mut min_y = f32::MAX;
    let mut max_y = f32::MIN;
    for point in hand.landmarks.iter().take(HAND_LANDMARKS) {
        min_x = min_x.min(point[0] * w);
        max_x = max_x.max(point[0] * w);
        min_y = min_y.min(point[1] * h);
        max_y = max_y.max(point[1] * h);
    }
    let width = (max_x - min_x).max(1.0);
    let height = (max_y - min_y).max(1.0);
    let x0 = hand.landmarks[0][0] * w;
    let y0 = hand.landmarks[0][1] * h;
    let x1 = hand.landmarks[9][0] * w;
    let y1 = hand.landmarks[9][1] * h;
    let rotation = normalize_radians(
        std::f32::consts::FRAC_PI_2 - (-(y1 - y0)).atan2(x1 - x0),
    );
    Some(transform_normalized_rect(
        NormalizedRect {
            x_center: (min_x + max_x) / 2.0 / w,
            y_center: (min_y + max_y) / 2.0 / h,
            width: width / w,
            height: height / h,
            rotation,
        },
        image_w,
        image_h,
        2.0,
        2.0,
        0.0,
        0.0,
        true,
    ))
}

/// Normalize and project one hand landmark model's output to full-image
/// coordinates, or `None` when the hand presence score is below 0.5.
pub fn decode_hand_landmarks(
    raw_landmarks: &[f32],
    raw_world: &[f32],
    presence: f32,
    handedness_raw: f32,
    padding: [f32; 4],
    roi: &NormalizedRect,
    image_w: u32,
    image_h: u32,
) -> Option<HandResult> {
    if raw_landmarks.len() < HAND_LANDMARKS * 3
        || raw_world.len() < HAND_LANDMARKS * 3
        || !presence.is_finite()
        || presence < 0.5
    {
        return None;
    }
    let sx = 1.0 - padding[0] - padding[2];
    let sy = 1.0 - padding[1] - padding[3];
    if sx <= 0.0 || sy <= 0.0 {
        return None;
    }
    let roi_rect = RotatedRect {
        center_x: roi.x_center * image_w as f32,
        center_y: roi.y_center * image_h as f32,
        width: roi.width * image_w as f32,
        height: roi.height * image_h as f32,
        rotation: roi.rotation,
    };
    let matrix = transform_matrix(&roi_rect, image_w as f32, image_h as f32);
    let z_scale = (matrix[0] * matrix[0] + matrix[4] * matrix[4]).sqrt();
    let mut landmarks = Vec::with_capacity(HAND_LANDMARKS);
    for i in 0..HAND_LANDMARKS {
        let x = (raw_landmarks[i * 3] / HAND_INPUT as f32 - padding[0]) / sx;
        let y = (raw_landmarks[i * 3 + 1] / HAND_INPUT as f32 - padding[1]) / sy;
        let z = (raw_landmarks[i * 3 + 2] / HAND_INPUT as f32 / 0.4) / sx;
        let px = x * matrix[0] + y * matrix[1] + matrix[3];
        let py = x * matrix[4] + y * matrix[5] + matrix[7];
        landmarks.push([px, py, z_scale * z]);
    }
    let c = roi.rotation.cos();
    let s = roi.rotation.sin();
    let mut world_landmarks = Vec::with_capacity(HAND_LANDMARKS);
    for i in 0..HAND_LANDMARKS {
        let x = raw_world[i * 3];
        let y = raw_world[i * 3 + 1];
        let z = raw_world[i * 3 + 2];
        world_landmarks.push([c * x - s * y, s * x + c * y, z]);
    }
    let right_hand = (1.0 - handedness_raw).clamp(0.0, 1.0);
    Some(HandResult {
        landmarks,
        world_landmarks,
        presence,
        right_hand,
    })
}

fn normalize_object(points: &mut [[f32; 3]]) {
    if points.is_empty() {
        return;
    }
    let origin = points[0];
    for point in points.iter_mut() {
        point[0] -= origin[0];
        point[1] -= origin[1];
        point[2] -= origin[2];
    }
    let mut min_x = f32::MAX;
    let mut max_x = f32::MIN_POSITIVE;
    let mut min_y = f32::MAX;
    let mut max_y = f32::MIN_POSITIVE;
    for point in points.iter() {
        min_x = min_x.min(point[0]);
        max_x = max_x.max(point[0]);
        min_y = min_y.min(point[1]);
        max_y = max_y.max(point[1]);
    }
    let scale = (max_x - min_x).max(max_y - min_y) + 1e-5;
    if !scale.is_finite() || scale <= 0.0 {
        return;
    }
    for point in points.iter_mut() {
        point[0] /= scale;
        point[1] /= scale;
        point[2] /= scale;
    }
}

fn rotate_around_half(points: &mut [[f32; 3]], rotation: f32) {
    if rotation == 0.0 {
        return;
    }
    let c = rotation.cos();
    let s = (-rotation).sin();
    for point in points.iter_mut() {
        let x = point[0] - 0.5;
        let y = point[1] - 0.5;
        *point = [x * c - y * s + 0.5, y * c + x * s + 0.5, point[2]];
    }
}

/// Build the gesture embedder's three tensor inputs from one hand:
/// normalized landmarks, world landmarks, and the right-hand score.
///
/// The landmark list is aspect-ratio normalized, rotated by `rotation`
/// (MediaPipe's gesture task passes the frame's rotation, normally 0) and
/// object-normalized around landmark 0; the world list is rotated and
/// object-normalized the same way.
pub fn gesture_tensor_inputs(
    hand: &HandResult,
    image_w: u32,
    image_h: u32,
    rotation: f32,
) -> (Vec<f32>, Vec<f32>, f32) {
    let max_dim = image_w.max(image_h) as f32;
    let width_scale = image_w as f32 / max_dim.max(1.0);
    let height_scale = image_h as f32 / max_dim.max(1.0);
    let mut hand_points: Vec<[f32; 3]> = hand
        .landmarks
        .iter()
        .map(|p| {
            [
                (p[0] - 0.5) * width_scale + 0.5,
                (p[1] - 0.5) * height_scale + 0.5,
                p[2],
            ]
        })
        .collect();
    rotate_around_half(&mut hand_points, rotation);
    normalize_object(&mut hand_points);

    let mut world_points = hand.world_landmarks.clone();
    rotate_around_half(&mut world_points, rotation);
    normalize_object(&mut world_points);

    let flatten = |points: &[[f32; 3]]| -> Vec<f32> {
        let mut out = Vec::with_capacity(points.len() * 3);
        for point in points {
            out.extend_from_slice(point);
        }
        out
    };
    (flatten(&hand_points), flatten(&world_points), hand.right_hand)
}

/// Pick the winning canned gesture label from the classifier's 8 probabilities.
pub fn decode_gesture(probabilities: &[f32]) -> Gesture {
    let mut best_index = 0usize;
    let mut best_score = f32::NEG_INFINITY;
    for (index, score) in probabilities.iter().take(GESTURE_LABELS.len()).enumerate() {
        if score.is_finite() && *score > best_score {
            best_score = *score;
            best_index = index;
        }
    }
    if !best_score.is_finite() {
        return Gesture {
            label: "None",
            score: 0.0,
        };
    }
    Gesture {
        label: GESTURE_LABELS[best_index],
        score: best_score.clamp(0.0, 1.0),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{PixelFormat, BYTES_PER_PIXEL};

    #[test]
    fn palm_anchors_cover_both_feature_maps() {
        let anchors = palm_anchors();
        assert_eq!(anchors.len(), PALM_ANCHORS);
        // First stride-8 cell: 24x24 grid with two anchors per cell.
        assert!((anchors[0].x_center - 0.5 / 24.0).abs() < 1e-6);
        assert!((anchors[0].y_center - 0.5 / 24.0).abs() < 1e-6);
        assert_eq!(anchors[0].w, 1.0);
        assert!((anchors[1151].x_center - 23.5 / 24.0).abs() < 1e-6);
        assert!((anchors[1151].y_center - 23.5 / 24.0).abs() < 1e-6);
        // The next anchor starts the 12x12 stride-16 grid, six per cell.
        assert!((anchors[1152].x_center - 0.5 / 12.0).abs() < 1e-6);
        assert!((anchors[1152].y_center - 0.5 / 12.0).abs() < 1e-6);
        assert!((anchors[2015].x_center - 11.5 / 12.0).abs() < 1e-6);
    }

    #[test]
    fn palm_decode_reads_one_planted_detection() {
        let anchors = palm_anchors();
        let mut regressors = vec![0.0f32; PALM_ANCHORS * 18];
        let mut scores = vec![-20.0f32; PALM_ANCHORS];
        let index = 7usize;
        let anchor = anchors[index];
        scores[index] = 2.0;
        regressors[index * 18] = 0.0;
        regressors[index * 18 + 1] = 0.0;
        regressors[index * 18 + 2] = 19.2; // 0.1 normalized
        regressors[index * 18 + 3] = 19.2;
        regressors[index * 18 + 4] = 0.0;
        regressors[index * 18 + 5] = 19.2;
        let detections = decode_palm_detections(&regressors, &scores, &anchors);
        assert_eq!(detections.len(), 1);
        let det = &detections[0];
        assert!((det.score - 1.0 / (1.0 + (-2.0f32).exp())).abs() < 1e-5);
        assert!((det.xmin + det.width / 2.0 - anchor.x_center).abs() < 1e-5);
        assert!((det.width - 0.1).abs() < 1e-5);
        assert!((det.keypoints[0][1] - (anchor.y_center + 0.1)).abs() < 1e-5);
    }

    #[test]
    fn letterbox_sampling_puts_the_picture_between_black_bars() {
        let mut data = vec![0u8; 2 * 1 * BYTES_PER_PIXEL];
        data[0..4].copy_from_slice(&[255, 0, 0, 255]);
        data[4..8].copy_from_slice(&[0, 0, 255, 255]);
        let frame = Frame::from_rgba(2, 1, 8, 0, data).expect("2x1 frame");
        assert_eq!(frame.format(), PixelFormat::Rgba8);
        let (tensor, padding) = sample_roi(&frame, 8, 8, None);
        assert!((padding[1] - 0.25).abs() < 1e-5);
        // Top rows are the vertical letterbox (at most a slight bilinear edge).
        assert!(tensor[0] < 0.1, "top-left is dark: {}", tensor[0]);
        // Middle rows carry the red left and blue right pixels.
        let row1_left = (4 * 8 + 1) * 3;
        let row1_right = (4 * 8 + 6) * 3;
        assert!(tensor[row1_left] > 0.7, "left pixel is red: {}", tensor[row1_left]);
        assert!(tensor[row1_left + 2] < 0.1);
        assert!(tensor[row1_right + 2] > 0.7, "right pixel is blue: {}", tensor[row1_right + 2]);
    }

    #[test]
    fn hand_tracking_roi_expands_the_landmark_box() {
        let mut landmarks = Vec::new();
        for i in 0..HAND_LANDMARKS {
            let t = i as f32 / (HAND_LANDMARKS - 1) as f32;
            landmarks.push([0.4 + 0.2 * t, 0.4 + 0.2 * (1.0 - t).abs(), 0.0]);
        }
        // Wrist at the bottom centre, middle MCP above it: upright hand.
        landmarks[0] = [0.5, 0.6, 0.0];
        landmarks[1] = [0.4, 0.5, 0.0];
        landmarks[9] = [0.5, 0.45, 0.0];
        let hand = HandResult {
            landmarks,
            world_landmarks: vec![[0.0, 0.0, 0.0]; HAND_LANDMARKS],
            presence: 0.9,
            right_hand: 0.5,
        };
        let roi = hand_landmark_roi(&hand, 100, 100).expect("landmarks form a ROI");
        assert!(roi.rotation.abs() < 1e-5, "upright hand: {}", roi.rotation);
        assert!((roi.x_center - 0.5).abs() < 1e-5, "{:?}", roi);
        assert!((roi.y_center - 0.5).abs() < 1e-5);
        assert!((roi.width - 0.4).abs() < 1e-5, "2x the 0.2 box: {}", roi.width);
        assert!((roi.height - 0.4).abs() < 1e-5, "square on the long side: {}", roi.height);
    }

    #[test]
    fn palm_roi_follows_the_rotation_and_expansion() {
        let detection = PalmDetection {
            score: 0.9,
            xmin: 0.4,
            ymin: 0.4,
            width: 0.2,
            height: 0.2,
            keypoints: [
                [0.5, 0.7],
                [0.5, 0.6],
                [0.5, 0.3],
                [0.4, 0.4],
                [0.6, 0.4],
                [0.5, 0.5],
                [0.5, 0.6],
            ],
        };
        let roi = palm_roi(&detection, 100, 100);
        assert!(roi.rotation.abs() < 1e-5, "wrist to MCP is upright: {}", roi.rotation);
        assert!((roi.x_center - 0.5).abs() < 1e-5);
        // shift_y -0.5 moves the centre up by half the box height, then 2.6x.
        assert!((roi.y_center - 0.4).abs() < 1e-5, "{}", roi.y_center);
        assert!((roi.width - 0.52).abs() < 1e-5, "{}", roi.width);
        assert!((roi.height - 0.52).abs() < 1e-5, "{}", roi.height);
    }

    #[test]
    fn hand_landmarks_project_and_become_gesture_inputs() {
        let raw = [112.0f32; 63];
        let mut world = [0.0f32; 63];
        for i in 0..HAND_LANDMARKS {
            world[i * 3] = 0.01 * i as f32;
            world[i * 3 + 1] = -0.005 * i as f32;
        }
        let roi = NormalizedRect {
            x_center: 0.5,
            y_center: 0.5,
            width: 1.0,
            height: 1.0,
            rotation: 0.0,
        };
        let hand = decode_hand_landmarks(&raw, &world, 0.9, 0.2, [0.0; 4], &roi, 100, 100)
            .expect("a present hand decodes");
        assert!((hand.landmarks[0][0] - 0.5).abs() < 1e-5);
        assert!((hand.landmarks[0][1] - 0.5).abs() < 1e-5);
        assert!((hand.right_hand - 0.8).abs() < 1e-5);
        assert!(
            decode_hand_landmarks(&raw, &world, 0.2, 0.2, [0.0; 4], &roi, 100, 100).is_none(),
            "a low presence score drops the hand"
        );

        let (hand_input, world_input, right) =
            gesture_tensor_inputs(&hand, 100, 100, 0.0);
        assert_eq!(hand_input.len(), HAND_LANDMARKS * 3);
        assert_eq!(world_input.len(), HAND_LANDMARKS * 3);
        assert!((right - 0.8).abs() < 1e-5);
        assert!(hand_input.iter().all(|v| v.is_finite()));
        assert!(world_input.iter().all(|v| v.is_finite()));
        assert_eq!(&hand_input[0..3], &[0.0, 0.0, 0.0], "landmark 0 is the origin");
    }

    #[test]
    fn gesture_probabilities_pick_the_metadata_label() {
        let mut probs = [0.01f32; 8];
        probs[5] = 0.9;
        let gesture = decode_gesture(&probs);
        assert_eq!(gesture.label, "Thumb_Up");
        assert!((gesture.score - 0.9).abs() < 1e-5);
        assert_eq!(decode_gesture(&[]).label, "None");
    }
}
