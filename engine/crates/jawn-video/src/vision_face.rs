//! Pure geometry, features and postprocessing for the MediaPipe face landmarker.
//!
//! The face detector is MediaPipe's 128×128 BlazeFace short-range model (896
//! SSD anchors) and the face landmark model is the 256×256 mesh with iris
//! (478 landmarks). The formulas follow MediaPipe's face_landmarker tasks
//! graph: letterboxed detection, eye-line rotated face ROI, landmark letterbox
//! removal and projection into full-frame coordinates. The derived features
//! and the eye-reading gaze measurement feed the page's gesture and gaze
//! checks without a browser face pass.
//!
//! Nothing here links TensorFlow Lite or touches a model file, so the default
//! build can test the contracts without weights; `vision_face_model.rs` drives
//! the two TFLite interpreters behind `--features vision`.

use crate::vision_hands::{
    normalize_radians, ssd_anchors, transform_matrix, transform_normalized_rect, Anchor,
    NormalizedRect, RotatedRect,
};
use crate::Frame;

/// The face detector's 128×128 input.
pub const FACE_INPUT: u32 = 128;
/// The face landmark model's 256×256 input.
pub const FACE_LANDMARK_INPUT: u32 = 256;
/// Anchors the face detector outputs (16×16×2 + 8×8×2 × three layers).
pub const FACE_ANCHORS: usize = 896;
/// Landmarks the face model outputs (468 mesh + 10 iris).
pub const FACE_LANDMARKS: usize = 478;

/// The 6-point eye contour order the browser gaze code uses: outer corner,
/// upper lid, inner corner, lower lid. `EYE_A` is the viewer-left eye, `EYE_B`
/// the viewer-right eye.
const EYE_A: [usize; 6] = [33, 160, 158, 133, 153, 144];
const EYE_B: [usize; 6] = [362, 385, 387, 263, 373, 380];
const NOSE_TIP: usize = 4;
const MOUTH_LEFT: usize = 61;
const MOUTH_RIGHT: usize = 291;
const MOUTH_TOP: usize = 0;
const MOUTH_BOTTOM: usize = 17;
const IRIS_A: usize = 468;
const IRIS_B: usize = 473;

/// One decoded face detection, relative to the input frame.
#[derive(Clone, Debug, PartialEq)]
pub struct FaceDetection {
    pub score: f32,
    pub xmin: f32,
    pub ymin: f32,
    pub width: f32,
    pub height: f32,
    /// Left eye, right eye, nose tip, mouth centre, right ear, left ear.
    pub keypoints: [[f32; 2]; 6],
}

/// The features the browser gesture checks read from one face sample.
#[derive(Clone, Debug, PartialEq)]
pub struct FaceFeatures {
    /// The detector box in normalized frame coordinates: [xmin, ymin, width, height].
    pub rect: [f32; 4],
    /// Eye-contour centroids in normalized frame coordinates.
    pub eyes: [[f32; 2]; 2],
    /// Iris centres (landmarks 468 and 473) in normalized frame coordinates.
    pub iris: [[f32; 2]; 2],
    /// The nose tip in normalized frame coordinates.
    pub nose: [f32; 2],
    /// The mouth centre in normalized frame coordinates.
    pub mouth: [f32; 2],
    /// Lip distance over mouth width (a gasp opens far taller than wide).
    pub mouth_open: f32,
    /// Mouth corners above the top lip, in mouth widths.
    pub mouth_raise: f32,
}

/// The eye-reading gaze features for one frame.
#[derive(Clone, Debug, PartialEq)]
pub struct GazeFeatures {
    /// Horizontal eye offset, clamped to [-2, 2].
    pub ex: f32,
    /// Vertical eye offset, clamped to [-2, 2].
    pub ey: f32,
    /// Head turn in eye-distance units, clamped to [-2, 2].
    pub yaw: f32,
    /// Head pitch in eye-distance units, clamped to [-2, 2].
    pub pitch: f32,
    /// Inter-ocular distance as a fraction of the frame width.
    pub scale: f32,
}

/// One face's landmarks, the detector box and the derived features.
#[derive(Clone, Debug, PartialEq)]
pub struct FaceResult {
    /// Full-frame normalized landmarks (x/y in 0..1, z scaled by the model).
    pub landmarks: Vec<[f32; 3]>,
    /// Face presence probability (sigmoid of the model's presence logit).
    pub presence: f32,
    /// The detector box in normalized frame coordinates.
    pub rect: [f32; 4],
    pub features: FaceFeatures,
    /// The eye-reading gaze features, when the frame's eyes can be read.
    pub gaze: Option<GazeFeatures>,
}

fn face_score(raw: f32) -> f32 {
    if !raw.is_finite() {
        return 0.0;
    }
    let clipped = raw.clamp(-100.0, 100.0);
    1.0 / (1.0 + (-clipped).exp())
}

/// The 896 SSD anchors of the short-range face detector, in model output order.
pub fn face_anchors() -> Vec<Anchor> {
    ssd_anchors(FACE_INPUT, FACE_ANCHORS)
}

/// Decode the face detector's `[896, 16]` boxes/keypoints and `[896, 1]`
/// scores into weighted-NMS detections in the letterboxed input's normalized
/// coordinates.
pub fn decode_face_detections(
    regressors: &[f32],
    scores: &[f32],
    anchors: &[Anchor],
) -> Vec<FaceDetection> {
    const COORDS: usize = 16;
    let boxes = anchors
        .len()
        .min(regressors.len() / COORDS)
        .min(scores.len());
    let mut detections = Vec::new();
    for i in 0..boxes {
        let score = face_score(scores[i]);
        if score < 0.5 {
            continue;
        }
        let offset = i * COORDS;
        let anchor = &anchors[i];
        let x_center = regressors[offset] / FACE_INPUT as f32 * anchor.w + anchor.x_center;
        let y_center = regressors[offset + 1] / FACE_INPUT as f32 * anchor.h + anchor.y_center;
        let width = regressors[offset + 2] / FACE_INPUT as f32 * anchor.w;
        let height = regressors[offset + 3] / FACE_INPUT as f32 * anchor.h;
        if !x_center.is_finite()
            || !y_center.is_finite()
            || !width.is_finite()
            || !height.is_finite()
            || width <= 0.0
            || height <= 0.0
        {
            continue;
        }
        let mut keypoints = [[0.0f32; 2]; 6];
        for (k, keypoint) in keypoints.iter_mut().enumerate() {
            let kx = regressors[offset + 4 + k * 2] / FACE_INPUT as f32 * anchor.w + anchor.x_center;
            let ky = regressors[offset + 5 + k * 2] / FACE_INPUT as f32 * anchor.h + anchor.y_center;
            *keypoint = [kx, ky];
        }
        detections.push(FaceDetection {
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

fn iou(a: &FaceDetection, b: &FaceDetection) -> f32 {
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

fn weighted_average(candidates: &[FaceDetection]) -> FaceDetection {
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
    let mut keypoints = [[0.0f32; 2]; 6];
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
fn weighted_nms(mut detections: Vec<FaceDetection>) -> Vec<FaceDetection> {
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

/// Undo the whole-frame letterbox padding on face detections.
pub fn remove_face_letterbox(detections: &mut [FaceDetection], padding: [f32; 4]) {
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

/// Turn one face detection into the face-landmark ROI: the detection box,
/// rotated so the observer-left to observer-right eye line is level, then
/// scaled 1.5× (MediaPipe's `DetectionsToRectsCalculator` and
/// `RectTransformationCalculator`).
pub fn face_roi(detection: &FaceDetection, image_w: u32, image_h: u32) -> NormalizedRect {
    let x_center = detection.xmin + detection.width / 2.0;
    let y_center = detection.ymin + detection.height / 2.0;
    let x0 = detection.keypoints[0][0] * image_w as f32;
    let y0 = detection.keypoints[0][1] * image_h as f32;
    let x1 = detection.keypoints[1][0] * image_w as f32;
    let y1 = detection.keypoints[1][1] * image_h as f32;
    let rotation = normalize_radians(-(-(y1 - y0)).atan2(x1 - x0));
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
        1.5,
        1.5,
        0.0,
        0.0,
        false,
    )
}

/// Normalize and project one face landmark model's output to full-image
/// coordinates, or `None` when the face presence probability is below 0.5.
pub fn decode_face_landmarks(
    raw_landmarks: &[f32],
    presence_logit: f32,
    padding: [f32; 4],
    roi: &NormalizedRect,
    image_w: u32,
    image_h: u32,
    rect: [f32; 4],
) -> Option<FaceResult> {
    let presence = face_score(presence_logit);
    if raw_landmarks.len() < FACE_LANDMARKS * 3 || !presence.is_finite() || presence < 0.5 {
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
    let mut landmarks = Vec::with_capacity(FACE_LANDMARKS);
    for i in 0..FACE_LANDMARKS {
        let x = (raw_landmarks[i * 3] / FACE_LANDMARK_INPUT as f32 - padding[0]) / sx;
        let y = (raw_landmarks[i * 3 + 1] / FACE_LANDMARK_INPUT as f32 - padding[1]) / sy;
        let z = (raw_landmarks[i * 3 + 2] / FACE_LANDMARK_INPUT as f32) / sx;
        let px = x * matrix[0] + y * matrix[1] + matrix[3];
        let py = x * matrix[4] + y * matrix[5] + matrix[7];
        landmarks.push([px, py, z_scale * z]);
    }
    let features = face_features(&landmarks, rect);
    Some(FaceResult {
        landmarks,
        presence,
        rect,
        features,
        gaze: None,
    })
}

fn point(landmarks: &[[f32; 3]], index: usize) -> [f32; 2] {
    [landmarks[index][0], landmarks[index][1]]
}

fn centroid(landmarks: &[[f32; 3]], indices: &[usize]) -> [f32; 2] {
    let mut x = 0.0;
    let mut y = 0.0;
    for &index in indices {
        x += landmarks[index][0];
        y += landmarks[index][1];
    }
    let n = indices.len().max(1) as f32;
    [x / n, y / n]
}

fn point_distance(a: [f32; 2], b: [f32; 2]) -> f32 {
    ((a[0] - b[0]).powi(2) + (a[1] - b[1]).powi(2)).sqrt()
}

/// Read the browser gesture features from the 478 face landmarks and the
/// detector box.
pub fn face_features(landmarks: &[[f32; 3]], rect: [f32; 4]) -> FaceFeatures {
    let eyes = [
        centroid(landmarks, &EYE_A),
        centroid(landmarks, &EYE_B),
    ];
    let iris = [point(landmarks, IRIS_A), point(landmarks, IRIS_B)];
    let nose = point(landmarks, NOSE_TIP);
    let left = point(landmarks, MOUTH_LEFT);
    let right = point(landmarks, MOUTH_RIGHT);
    let top = point(landmarks, MOUTH_TOP);
    let bottom = point(landmarks, MOUTH_BOTTOM);
    let width = point_distance(left, right);
    let (mouth_open, mouth_raise) = if width > 0.0 && width.is_finite() {
        (
            (bottom[1] - top[1]).abs() / width,
            (top[1] - (left[1] + right[1]) / 2.0) / width,
        )
    } else {
        (0.0, 0.0)
    };
    let mouth = [
        (left[0] + right[0] + top[0] + bottom[0]) / 4.0,
        (left[1] + right[1] + top[1] + bottom[1]) / 4.0,
    ];
    FaceFeatures {
        rect,
        eyes,
        iris,
        nose,
        mouth,
        mouth_open,
        mouth_raise,
    }
}

fn clamp_unit(value: f32) -> f32 {
    if !value.is_finite() {
        return 0.0;
    }
    value.clamp(-2.0, 2.0)
}

fn point_in_poly(x: f32, y: f32, poly: &[[f32; 2]; 6]) -> bool {
    let mut inside = false;
    let mut j = poly.len() - 1;
    for i in 0..poly.len() {
        let (xi, yi) = (poly[i][0], poly[i][1]);
        let (xj, yj) = (poly[j][0], poly[j][1]);
        let dy = yj - yi;
        let denom = if dy == 0.0 { 1e-9 } else { dy };
        if ((yi > y) != (yj > y)) && (x < (xj - xi) * (y - yi) / denom + xi) {
            inside = !inside;
        }
        j = i;
    }
    inside
}

/// One eye's dark-pupil centroid inside the inset 6-point contour, projected
/// onto the eye's corner axis and normalized by half the corner distance.
fn eye_reading(frame: &Frame, points: &[[f32; 2]; 6]) -> Option<(f32, f32)> {
    let mut a = points[0];
    let mut b = points[3];
    if a[0] > b[0] {
        std::mem::swap(&mut a, &mut b);
    }
    let span = point_distance(a, b);
    if !(span > 5.0) {
        return None;
    }
    let ux = (b[0] - a[0]) / span;
    let uy = (b[1] - a[1]) / span;
    let mut vx = -uy;
    let mut vy = ux;
    if vy < 0.0 {
        vx = -vx;
        vy = -vy;
    }
    let mut ec = [0.0f32; 2];
    for p in points {
        ec[0] += p[0];
        ec[1] += p[1];
    }
    ec[0] /= 6.0;
    ec[1] /= 6.0;
    let half = span / 2.0;
    let mut top = f32::INFINITY;
    let mut bottom = f32::NEG_INFINITY;
    for p in points {
        let v = (p[0] - ec[0]) * vx + (p[1] - ec[1]) * vy;
        top = top.min(v);
        bottom = bottom.max(v);
    }
    if !((bottom - top) > span * 0.16) {
        return None;
    }
    let mut poly = [[0.0f32; 2]; 6];
    let mut x0 = f32::INFINITY;
    let mut y0 = f32::INFINITY;
    let mut x1 = f32::NEG_INFINITY;
    let mut y1 = f32::NEG_INFINITY;
    for (slot, p) in poly.iter_mut().zip(points) {
        let qx = ec[0] + (p[0] - ec[0]) * 0.80;
        let qy = ec[1] + (p[1] - ec[1]) * 0.80;
        *slot = [qx, qy];
        x0 = x0.min(qx);
        y0 = y0.min(qy);
        x1 = x1.max(qx);
        y1 = y1.max(qy);
    }
    let width = frame.width().max(1) as f32;
    let height = frame.height().max(1) as f32;
    let x0 = x0.floor().max(0.0);
    let y0 = y0.floor().max(0.0);
    let x1 = x1.ceil().min(width - 1.0);
    let y1 = y1.ceil().min(height - 1.0);
    let bw = x1 - x0 + 1.0;
    let bh = y1 - y0 + 1.0;
    if bw < 3.0 || bh < 3.0 {
        return None;
    }
    let mut xs: Vec<f32> = Vec::new();
    let mut ys: Vec<f32> = Vec::new();
    let mut gs: Vec<f32> = Vec::new();
    for y in y0 as i32..=y1 as i32 {
        for x in x0 as i32..=x1 as i32 {
            if !point_in_poly(x as f32 + 0.5, y as f32 + 0.5, &poly) {
                continue;
            }
            let Some(pixel) = frame.pixel(x as u32, y as u32) else {
                continue;
            };
            let g = 0.299 * pixel[0] as f32 + 0.587 * pixel[1] as f32 + 0.114 * pixel[2] as f32;
            xs.push(x as f32);
            ys.push(y as f32);
            gs.push(g);
        }
    }
    let count = gs.len();
    if count < 12 {
        return None;
    }
    let mut sorted = gs.clone();
    sorted.sort_by(|p, q| p.partial_cmp(q).unwrap_or(std::cmp::Ordering::Equal));
    let dark = sorted[(count as f32 * 0.10).floor() as usize];
    let light = sorted[(count as f32 * 0.75).floor() as usize];
    if !(light - dark >= 10.0) {
        return None;
    }
    let threshold = dark + (light - dark) * 0.50;
    let mut su = 0.0f32;
    let mut sv = 0.0f32;
    let mut sw = 0.0f32;
    let mut dark_n = 0usize;
    for i in 0..count {
        if gs[i] >= threshold {
            continue;
        }
        let wt = threshold - gs[i] + 0.5;
        let du = (xs[i] - ec[0]) * ux + (ys[i] - ec[1]) * uy;
        let dv = (xs[i] - ec[0]) * vx + (ys[i] - ec[1]) * vy;
        su += du * wt;
        sv += dv * wt;
        sw += wt;
        dark_n += 1;
    }
    if sw <= 0.0 || dark_n < 3 || dark_n as f32 > count as f32 * 0.75 {
        return None;
    }
    Some((
        clamp_unit((su / sw) / half),
        clamp_unit((sv / sw) / half),
    ))
}

fn pixel_contour(landmarks: &[[f32; 3]], indices: &[usize; 6], w: f32, h: f32) -> [[f32; 2]; 6] {
    let mut out = [[0.0f32; 2]; 6];
    for (slot, &index) in out.iter_mut().zip(indices) {
        slot[0] = landmarks[index][0] * w;
        slot[1] = landmarks[index][1] * h;
    }
    out
}

/// The eye-reading gaze features for one frame: both dark-pupil eye centroids
/// and the nose-tip head pose. A frame is dropped when the eyes disagree or
/// the eye contrast is too low to trust.
pub fn gaze_features(frame: &Frame, landmarks: &[[f32; 3]]) -> Option<GazeFeatures> {
    if landmarks.len() < FACE_LANDMARKS {
        return None;
    }
    let w = frame.width().max(1) as f32;
    let h = frame.height().max(1) as f32;
    let eye_a = pixel_contour(landmarks, &EYE_A, w, h);
    let eye_b = pixel_contour(landmarks, &EYE_B, w, h);
    let left = eye_reading(frame, &eye_a)?;
    let right = eye_reading(frame, &eye_b)?;
    if (left.0 - right.0).abs() > 1.0 || (left.1 - right.1).abs() > 1.2 {
        return None;
    }
    let lc = centroid(&eye_a.map(|p| [p[0], p[1], 0.0]), &[0, 1, 2, 3, 4, 5]);
    let rc = centroid(&eye_b.map(|p| [p[0], p[1], 0.0]), &[0, 1, 2, 3, 4, 5]);
    let iod = point_distance(lc, rc);
    if !(iod > 4.0) {
        return None;
    }
    let mx = (lc[0] + rc[0]) / 2.0;
    let my = (lc[1] + rc[1]) / 2.0;
    let ux = (rc[0] - lc[0]) / iod;
    let uy = (rc[1] - lc[1]) / iod;
    let mut vx = -uy;
    let mut vy = ux;
    if vy < 0.0 {
        vx = -vx;
        vy = -vy;
    }
    let nose = [landmarks[NOSE_TIP][0] * w, landmarks[NOSE_TIP][1] * h];
    let dx = nose[0] - mx;
    let dy = nose[1] - my;
    Some(GazeFeatures {
        ex: clamp_unit((left.0 + right.0) / 2.0),
        ey: clamp_unit((left.1 + right.1) / 2.0),
        yaw: clamp_unit((dx * ux + dy * uy) / iod),
        pitch: clamp_unit((dx * vx + dy * vy) / iod),
        scale: iod / w.max(1.0),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::BYTES_PER_PIXEL;

    fn planted_detection(keypoints: [[f32; 2]; 6]) -> FaceDetection {
        FaceDetection {
            score: 0.9,
            xmin: 0.4,
            ymin: 0.4,
            width: 0.2,
            height: 0.2,
            keypoints,
        }
    }

    fn flat_keypoints() -> [[f32; 2]; 6] {
        [
            [0.45, 0.5],
            [0.55, 0.5],
            [0.5, 0.55],
            [0.5, 0.6],
            [0.4, 0.5],
            [0.6, 0.5],
        ]
    }

    #[test]
    fn face_anchors_cover_the_three_feature_grids() {
        let anchors = face_anchors();
        assert_eq!(anchors.len(), FACE_ANCHORS);
        // First stride-8 cell: 16x16 grid with two anchors per cell.
        assert!((anchors[0].x_center - 0.5 / 16.0).abs() < 1e-6);
        assert!((anchors[0].y_center - 0.5 / 16.0).abs() < 1e-6);
        assert!((anchors[511].x_center - 15.5 / 16.0).abs() < 1e-6);
        assert!((anchors[511].y_center - 15.5 / 16.0).abs() < 1e-6);
        // The next anchor starts the 8x8 stride-16 grid, two per cell.
        assert!((anchors[512].x_center - 0.5 / 8.0).abs() < 1e-6);
        assert!((anchors[512].y_center - 0.5 / 8.0).abs() < 1e-6);
        assert!((anchors[895].x_center - 7.5 / 8.0).abs() < 1e-6);
        assert!((anchors[895].y_center - 7.5 / 8.0).abs() < 1e-6);
    }

    #[test]
    fn face_decode_reads_one_planted_detection() {
        let anchors = face_anchors();
        let mut regressors = vec![0.0f32; FACE_ANCHORS * 16];
        let mut scores = vec![-20.0f32; FACE_ANCHORS];
        let index = 7usize;
        let anchor = anchors[index];
        scores[index] = 2.0;
        regressors[index * 16 + 2] = 12.8; // 0.1 normalized at 128 input
        regressors[index * 16 + 3] = 12.8;
        regressors[index * 16 + 4] = 12.8;
        regressors[index * 16 + 5] = -12.8;
        let detections = decode_face_detections(&regressors, &scores, &anchors);
        assert_eq!(detections.len(), 1);
        let det = &detections[0];
        assert!((det.score - 1.0 / (1.0 + (-2.0f32).exp())).abs() < 1e-5);
        assert!((det.xmin + det.width / 2.0 - anchor.x_center).abs() < 1e-5);
        assert!((det.width - 0.1).abs() < 1e-5);
        assert!((det.keypoints[0][0] - (anchor.x_center + 0.1)).abs() < 1e-5);
        assert!((det.keypoints[0][1] - (anchor.y_center - 0.1)).abs() < 1e-5);
    }

    #[test]
    fn face_roi_follows_the_eye_line_and_expands() {
        let roi = face_roi(&planted_detection(flat_keypoints()), 100, 100);
        assert!(roi.rotation.abs() < 1e-5, "level eyes: {}", roi.rotation);
        assert!((roi.x_center - 0.5).abs() < 1e-5);
        assert!((roi.y_center - 0.5).abs() < 1e-5);
        assert!((roi.width - 0.3).abs() < 1e-5, "{}", roi.width);
        assert!((roi.height - 0.3).abs() < 1e-5, "{}", roi.height);

        let mut rolled = flat_keypoints();
        rolled[1] = [0.45, 0.4]; // right eye directly above the left: a roll
        let roi = face_roi(&planted_detection(rolled), 100, 100);
        assert!((roi.rotation + std::f32::consts::FRAC_PI_2).abs() < 1e-5, "{}", roi.rotation);
    }

    #[test]
    fn face_landmarks_project_and_read_the_eyes_and_mouth() {
        let mut raw = vec![0.0f32; FACE_LANDMARKS * 3];
        for i in 0..FACE_LANDMARKS {
            raw[i * 3] = 128.0;
            raw[i * 3 + 1] = 128.0;
        }
        let roi = NormalizedRect {
            x_center: 0.5,
            y_center: 0.5,
            width: 1.0,
            height: 1.0,
            rotation: 0.0,
        };
        let face = decode_face_landmarks(&raw, 2.0, [0.0; 4], &roi, 100, 100, [0.4, 0.4, 0.2, 0.2])
            .expect("a present face decodes");
        assert_eq!(face.landmarks.len(), FACE_LANDMARKS);
        assert!((face.landmarks[0][0] - 0.5).abs() < 1e-5);
        assert!((face.landmarks[0][1] - 0.5).abs() < 1e-5);
        assert!(face.presence > 0.5);
        assert_eq!(face.features.rect, [0.4, 0.4, 0.2, 0.2]);
        assert!(decode_face_landmarks(&raw, -5.0, [0.0; 4], &roi, 100, 100, [0.0; 4]).is_none());

        // Letterbox removal: a quarter bar on each side leaves the centre.
        let face = decode_face_landmarks(
            &raw,
            2.0,
            [0.25, 0.0, 0.25, 0.0],
            &roi,
            100,
            100,
            [0.0; 4],
        )
        .expect("the centre landmark decodes");
        assert!((face.landmarks[0][0] - 0.5).abs() < 1e-5);
    }

    #[test]
    fn face_features_read_the_mouth_metrics() {
        let mut landmarks = vec![[0.0f32; 3]; FACE_LANDMARKS];
        landmarks[EYE_A[0]] = [0.4, 0.5, 0.0];
        for &index in &EYE_A {
            landmarks[index] = [0.4, 0.5, 0.0];
        }
        for &index in &EYE_B {
            landmarks[index] = [0.6, 0.5, 0.0];
        }
        landmarks[IRIS_A] = [0.4, 0.5, 0.0];
        landmarks[IRIS_B] = [0.6, 0.5, 0.0];
        landmarks[NOSE_TIP] = [0.5, 0.58, 0.0];
        landmarks[MOUTH_LEFT] = [0.4, 0.7, 0.0];
        landmarks[MOUTH_RIGHT] = [0.6, 0.7, 0.0];
        landmarks[MOUTH_TOP] = [0.5, 0.68, 0.0];
        landmarks[MOUTH_BOTTOM] = [0.5, 0.76, 0.0];
        let features = face_features(&landmarks, [0.3, 0.3, 0.4, 0.5]);
        assert!((features.eyes[0][0] - 0.4).abs() < 1e-5);
        assert!((features.eyes[1][0] - 0.6).abs() < 1e-5);
        assert!((features.iris[0][0] - 0.4).abs() < 1e-5);
        assert!((features.nose[1] - 0.58).abs() < 1e-5);
        // width 0.2, top 0.68, bottom 0.76, corners at 0.7
        assert!((features.mouth_open - 0.4).abs() < 1e-5, "{}", features.mouth_open);
        assert!((features.mouth_raise - (-0.1)).abs() < 1e-5, "{}", features.mouth_raise);
        assert!((features.mouth[0] - 0.5).abs() < 1e-5);
    }

    fn eye_frame(width: u32, height: u32) -> Frame {
        let mut data = vec![255u8; (width * height) as usize * BYTES_PER_PIXEL];
        // A dark pupil in the middle of each synthetic eye.
        for y in 43..48 {
            for x in 27..32 {
                let at = ((y * width + x) as usize) * BYTES_PER_PIXEL;
                data[at] = 15;
                data[at + 1] = 15;
                data[at + 2] = 15;
            }
        }
        for y in 43..48 {
            for x in 77..82 {
                let at = ((y * width + x) as usize) * BYTES_PER_PIXEL;
                data[at] = 15;
                data[at + 1] = 15;
                data[at + 2] = 15;
            }
        }
        Frame::from_rgba(width, height, width as usize * BYTES_PER_PIXEL, 0, data)
            .expect("test frame")
    }

    fn eye_landmarks(width: f32, height: f32) -> Vec<[f32; 3]> {
        let mut landmarks = vec![[0.0f32; 3]; FACE_LANDMARKS];
        let left_px = [
            [20.0f32, 45.0],
            [24.0, 40.0],
            [28.0, 40.0],
            [33.0, 45.0],
            [28.0, 50.0],
            [24.0, 50.0],
        ];
        let right_px = [
            [70.0f32, 45.0],
            [74.0, 40.0],
            [78.0, 40.0],
            [83.0, 45.0],
            [78.0, 50.0],
            [74.0, 50.0],
        ];
        for (slot, index) in EYE_A.iter().enumerate() {
            landmarks[*index] = [
                left_px[slot][0] / width,
                left_px[slot][1] / height,
                0.0,
            ];
        }
        for (slot, index) in EYE_B.iter().enumerate() {
            landmarks[*index] = [
                right_px[slot][0] / width,
                right_px[slot][1] / height,
                0.0,
            ];
        }
        landmarks[NOSE_TIP] = [50.0 / width, 52.0 / height, 0.0];
        landmarks
    }

    #[test]
    fn gaze_reads_both_pupils_and_the_head_pose() {
        let frame = eye_frame(100, 100);
        let mut landmarks = eye_landmarks(100.0, 100.0);
        let gaze = gaze_features(&frame, &landmarks).expect("both pupils are readable");
        assert!(gaze.ex.abs() < 0.5, "pupils sit in the eye centres: {}", gaze.ex);
        assert!(gaze.ey.abs() < 0.5, "{}", gaze.ey);
        assert!(gaze.yaw.is_finite() && gaze.pitch.is_finite());
        assert!((gaze.scale - 0.5).abs() < 0.1, "{}", gaze.scale);

        // With no dark pupil the eye contrast is flat and the frame is dropped.
        let blank = Frame::from_rgba(
            100,
            100,
            100 * BYTES_PER_PIXEL,
            0,
            vec![255u8; 100 * 100 * BYTES_PER_PIXEL],
        )
        .expect("blank frame");
        assert!(gaze_features(&blank, &landmarks).is_none());
        // A face with fewer than 478 landmarks is not a face sample.
        landmarks.truncate(468);
        assert!(gaze_features(&frame, &landmarks).is_none());
    }
}
