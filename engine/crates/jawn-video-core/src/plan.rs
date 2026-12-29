//! A video plan: the ordered insert list, validated and repaired on read.
//!
//! The shape mirrors the audio plan's inserts (`engine/crates/jawn-audio-dsp/src/plan.rs`): a wire
//! name, a bypass flag, and a control map whose keys are the knobs the effect
//! understands. The order of the list is the chain order, applied left to
//! right; a bypassed insert stays in the list and in the plan's report but is
//! skipped when the [`Pipeline`] is built, so a later `param` can open it
//! without rebuilding the plan (`docs/video-engine.md` §4.2, §4.5).
//!
//! This slice implements the pixel-preserving part of the catalogue (§5.2):
//! `grayscale`, `mirror`, `brightness`, `contrast`, `saturation`, `hue`,
//! `color_balance`, `sharpen`, `blur`, `vignette` and `grain`, plus the repair
//! rules around them. Effects that change the picture's geometry (`crop`,
//! `scale`, `rotate`) and the timeline effects (`crossfade`, `wipe`, `freeze`)
//! need a separate stage, because the [`Effect`] contract forbids changing
//! dimensions, stride or format.
//!
//! No JSON parser is here yet. The engine `video` command will read the wire
//! form described in the design note and build these structs; the validation
//! and repair below are what that reader must call.

use std::collections::BTreeMap;
use std::fmt;
use std::path::Path;

use crate::{
    Bloom, Blur, Brightness, Cartoon, ChromaKey, ChromaticAberration, ColorBalance, Colourize,
    Contrast, Crt, Duotone, Effect, FilmGrain, Frame, GaussianBlur, GeometryOp, GeometryPlan,
    Glitch, Grain, Grayscale, Halftone, Hue, KawaseBlur, LensDistortion, LiftGammaGain, Lut3d,
    Mirror, MotionBlur, Perspective, Pipeline, Pixelate, Saturation, Sepia, ShapeMask, Sharpen,
    TimePlan, TimelineOp, TimelinePlan, Trails, Transform2d, Unsharp, Vignette, ZoomBlur,
};

/// The effect names this slice can build.
pub const SUPPORTED_EFFECTS: &[&str] = &[
    "grayscale",
    "mirror",
    "brightness",
    "contrast",
    "saturation",
    "hue",
    "color_balance",
    "sharpen",
    "blur",
    "vignette",
    "grain",
    "chroma_key",
    "cartoon",
    "sepia",
    "colourize",
    "lift_gamma_gain",
    "duotone",
    "lut",
    "bloom",
    "lens_distortion",
    "chromatic_aberration",
    "gaussian_blur",
    "kawase_blur",
    "motion_blur",
    "zoom_blur",
    "unsharp",
    "film_grain",
    "glitch",
    "crt",
    "pixelate",
    "halftone",
    "transform",
    "shape_mask",
    "perspective",
    "trails",
];

/// True when this slice has an implementation for `name`.
pub fn is_known_effect(name: &str) -> bool {
    SUPPORTED_EFFECTS.contains(&name)
}

/// The accepted range of every known control, as natural units.
///
/// The UI's `0..=100` mapping happens on the control path; a plan stores the
/// value the effect reads. An insert may omit a control (the builder's default
/// applies) and may carry a control this table does not name (it is ignored,
/// which is how a newer pedal can reach an older engine without failing).
const CONTROL_RANGES: &[(&str, &str, i64, i64)] = &[
    ("brightness", "level", BRIGHTNESS_MIN, BRIGHTNESS_MAX),
    ("contrast", "amount", -100, 100),
    ("contrast", "pivot", 0, 255),
    ("saturation", "amount", -100, 100),
    ("hue", "degrees", -180, 180),
    ("color_balance", "low", -255, 255),
    ("color_balance", "mid", -255, 255),
    ("color_balance", "high", -255, 255),
    ("sharpen", "amount", 0, 100),
    ("blur", "radius", 0, 64),
    ("vignette", "amount", 0, 100),
    ("vignette", "radius", 0, 100),
    ("grain", "amount", 0, 100),
    ("chroma_key", "hue", 0, 359),
    ("chroma_key", "tolerance", 0, 100),
    ("chroma_key", "softness", 0, 100),
    ("chroma_key", "min_sat", 0, 100),
    ("chroma_key", "fill_r", 0, 255),
    ("chroma_key", "fill_g", 0, 255),
    ("chroma_key", "fill_b", 0, 255),
    ("cartoon", "levels", 2, 64),
    ("cartoon", "edge", 0, 100),
    ("cartoon", "threshold", 0, 255),
    ("sepia", "mix", 0, 100),
    ("colourize", "strength", 0, 100),
    ("chroma_key", "spill", 0, 100),
    ("lift_gamma_gain", "lift", -100, 100),
    ("lift_gamma_gain", "gamma", -100, 100),
    ("lift_gamma_gain", "gain", -100, 100),
    ("lift_gamma_gain", "temperature", -100, 100),
    ("lift_gamma_gain", "tint", -100, 100),
    ("duotone", "shadow_r", 0, 255),
    ("duotone", "shadow_g", 0, 255),
    ("duotone", "shadow_b", 0, 255),
    ("duotone", "highlight_r", 0, 255),
    ("duotone", "highlight_g", 0, 255),
    ("duotone", "highlight_b", 0, 255),
    ("duotone", "mix", 0, 100),
    ("lut", "preset", 0, 4),
    ("lut", "amount", 0, 100),
    ("bloom", "threshold", 0, 255),
    ("bloom", "radius", 0, 64),
    ("bloom", "amount", 0, 100),
    ("bloom", "tint", 0, 100),
    ("lens_distortion", "amount", -100, 100),
    ("chromatic_aberration", "amount", 0, 100),
    ("gaussian_blur", "radius", 0, 64),
    ("kawase_blur", "radius", 0, 64),
    ("motion_blur", "angle", 0, 359),
    ("motion_blur", "distance", 1, 64),
    ("zoom_blur", "amount", 0, 100),
    ("zoom_blur", "cx", 0, 100),
    ("zoom_blur", "cy", 0, 100),
    ("unsharp", "amount", 0, 100),
    ("unsharp", "radius", 1, 16),
    ("film_grain", "amount", 0, 100),
    ("film_grain", "size", 1, 8),
    ("glitch", "amount", 0, 100),
    ("glitch", "block", 1, 64),
    ("crt", "curvature", 0, 100),
    ("crt", "scanlines", 0, 100),
    ("crt", "mask", 0, 100),
    ("crt", "jitter", 0, 100),
    ("pixelate", "size", 1, 128),
    ("halftone", "size", 1, 64),
    ("halftone", "mix", 0, 100),
    ("transform", "x", -100, 100),
    ("transform", "y", -100, 100),
    ("transform", "zoom", 0, 400),
    ("transform", "rotate", -180, 180),
    ("transform", "anchor_x", 0, 100),
    ("transform", "anchor_y", 0, 100),
    ("shape_mask", "shape", 0, 1),
    ("shape_mask", "x", 0, 100),
    ("shape_mask", "y", 0, 100),
    ("shape_mask", "width", 1, 100),
    ("shape_mask", "height", 1, 100),
    ("shape_mask", "feather", 0, 100),
    ("shape_mask", "invert", 0, 1),
    ("perspective", "tl_x", -100, 100),
    ("perspective", "tl_y", -100, 100),
    ("perspective", "tr_x", -100, 100),
    ("perspective", "tr_y", -100, 100),
    ("perspective", "bl_x", -100, 100),
    ("perspective", "bl_y", -100, 100),
    ("perspective", "br_x", -100, 100),
    ("perspective", "br_y", -100, 100),
    ("trails", "count", 1, 16),
    ("trails", "decay", 0, 100),
    ("trails", "mix", 0, 100),
];

/// The accepted range for one control, or `None` when the pair is not known.
fn control_range(effect: &str, control: &str) -> Option<(i64, i64)> {
    CONTROL_RANGES
        .iter()
        .find(|&&(name, key, _, _)| name == effect && key == control)
        .map(|&(_, _, min, max)| (min, max))
}

/// The control range for `brightness.level`.
///
/// The catalogue's UI range is `0..100`; this slice's plan control is already
/// the effect's natural additive delta, so the meaningful range is
/// `-255..=255`. The UI-to-delta mapping belongs to the control path, not to
/// the plan's repair.
pub const BRIGHTNESS_MIN: i64 = -255;
/// See [`BRIGHTNESS_MIN`].
pub const BRIGHTNESS_MAX: i64 = 255;

/// The largest dimension a geometry control may name. The geometry stage still
/// enforces its byte cap when the plan runs.
pub const GEOMETRY_MAX_DIMENSION: i64 = crate::geometry::MAX_DIMENSION as i64;

/// The longest freeze or transition a timeline control may name.
pub const TIMELINE_MAX_FRAMES: i64 = 100_000;

/// The widest wipe feather, in pixels.
pub const WIPE_FEATHER_MAX: i64 = 4_096;

/// One insert in the plan.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Insert {
    /// The wire name, for example `brightness`.
    pub name: String,
    /// Keep the insert in the chain but out of the signal path.
    pub bypass: bool,
    /// The insert's knobs, keyed by the control name the effect reads.
    pub controls: BTreeMap<String, i64>,
    /// An optional file this insert reads, when its effect has one. Only `lut`
    /// uses it today: a `.cube` or `.3dl` colour table. The path is resolved
    /// when the worker rebuilds its pipeline, never per frame, and a bad path
    /// falls back to the preset look instead of failing the plan.
    pub source: Option<String>,
}

impl Insert {
    /// A non-bypassed insert with no controls.
    pub fn new(name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            bypass: false,
            controls: BTreeMap::new(),
            source: None,
        }
    }

    /// Set one control, builder style.
    pub fn with_control(mut self, name: impl Into<String>, value: i64) -> Self {
        self.controls.insert(name.into(), value);
        self
    }

    /// Name the file this insert reads, builder style.
    pub fn with_source(mut self, path: impl Into<String>) -> Self {
        self.source = Some(path.into());
        self
    }

    /// Set the bypass flag, builder style.
    pub fn with_bypass(mut self, bypass: bool) -> Self {
        self.bypass = bypass;
        self
    }
}

/// An ordered effect list — the video insert chain.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct VideoPlan {
    /// The inserts in chain order.
    pub inserts: Vec<Insert>,
    /// Optional shape changes, applied before the inserts.
    pub geometry: Option<GeometryPlan>,
    /// Optional temporal effects, applied after the inserts.
    pub timeline: Option<TimelinePlan>,
    /// Optional playback speed for a silent source.
    pub time: Option<TimePlan>,
}

impl VideoPlan {
    /// An empty plan: the identity.
    pub fn new() -> Self {
        Self::default()
    }

    /// A plan over an existing insert list.
    pub fn with_inserts(inserts: Vec<Insert>) -> Self {
        Self {
            inserts,
            geometry: None,
            timeline: None,
            time: None,
        }
    }

    /// Attach a playback-speed stage, builder style.
    pub fn with_time(mut self, time: TimePlan) -> Self {
        self.time = Some(time);
        self
    }

    /// Attach a geometry chain, builder style.
    pub fn with_geometry(mut self, geometry: GeometryPlan) -> Self {
        self.geometry = Some(geometry);
        self
    }

    /// Attach a timeline chain, builder style.
    pub fn with_timeline(mut self, timeline: TimelinePlan) -> Self {
        self.timeline = Some(timeline);
        self
    }

    /// Append one geometry op, builder style.
    pub fn push_geometry(&mut self, op: GeometryOp) -> &mut Self {
        self.geometry
            .get_or_insert_with(GeometryPlan::new)
            .ops
            .push(op);
        self
    }

    /// Append one timeline op, builder style.
    pub fn push_timeline(&mut self, op: TimelineOp) -> &mut Self {
        self.timeline
            .get_or_insert_with(TimelinePlan::new)
            .ops
            .push(op);
        self
    }

    /// Append one insert, builder style.
    pub fn push(&mut self, insert: Insert) -> &mut Self {
        self.inserts.push(insert);
        self
    }

    /// The geometry op names in chain order, or an empty list.
    pub fn geometry_names(&self) -> Vec<&str> {
        self.geometry
            .as_ref()
            .map(GeometryPlan::names)
            .unwrap_or_default()
    }

    /// The timeline op names in chain order, or an empty list.
    pub fn timeline_names(&self) -> Vec<&str> {
        self.timeline
            .as_ref()
            .map(TimelinePlan::names)
            .unwrap_or_default()
    }

    /// The names in chain order, including bypassed inserts.
    pub fn names(&self) -> Vec<&str> {
        self.inserts
            .iter()
            .map(|insert| insert.name.as_str())
            .collect()
    }

    /// Build the effect chain this plan describes.
    ///
    /// Bypassed and unknown inserts are skipped, but the order of the remaining
    /// inserts is preserved exactly.
    pub fn pipeline(&self) -> Pipeline {
        let mut pipeline = Pipeline::new();
        for insert in &self.inserts {
            if insert.bypass {
                continue;
            }
            if let Some(effect) = build_effect(insert) {
                pipeline.push_boxed(effect);
            }
        }
        pipeline
    }

    /// Run the plan over one frame, through the existing [`Pipeline`].
    ///
    /// This builds the chain for each call, which is right for a still or a
    /// test. A frame loop should call [`VideoPlan::pipeline`] once and reuse
    /// that pipeline, so the chain allocates nothing per frame.
    pub fn apply(&self, frame: &mut Frame) {
        self.pipeline().apply(frame);
    }

    /// Check the plan without changing it.
    ///
    /// Returns every problem found; an empty vector is a valid plan. This is
    /// the read path's gate; [`VideoPlan::repair`] is the mutating counterpart.
    pub fn validate(&self) -> Result<(), Vec<PlanProblem>> {
        let mut problems = Vec::new();
        for (index, insert) in self.inserts.iter().enumerate() {
            if !is_known_effect(&insert.name) {
                problems.push(PlanProblem::UnknownEffect {
                    index,
                    name: insert.name.clone(),
                });
                continue;
            }
            for (control, &value) in &insert.controls {
                if let Some((min, max)) = control_range(&insert.name, control) {
                    if !(min..=max).contains(&value) {
                        problems.push(PlanProblem::ControlOutOfRange {
                            index,
                            effect: insert.name.clone(),
                            control: control.clone(),
                            value,
                            min,
                            max,
                        });
                    }
                }
            }
        }
        if let Some(geometry) = &self.geometry {
            for (index, op) in geometry.ops.iter().enumerate() {
                for (control, value, min, max) in geometry_controls(op) {
                    if !(min..=max).contains(&value) {
                        problems.push(PlanProblem::GeometryControlOutOfRange {
                            index,
                            op: op.name().to_string(),
                            control: control.to_string(),
                            value,
                            min,
                            max,
                        });
                    }
                }
            }
        }
        if let Some(timeline) = &self.timeline {
            for (index, op) in timeline.ops.iter().enumerate() {
                for (control, value, min, max) in timeline_controls(op) {
                    if !(min..=max).contains(&value) {
                        problems.push(PlanProblem::TimelineControlOutOfRange {
                            index,
                            op: op.name().to_string(),
                            control: control.to_string(),
                            value,
                            min,
                            max,
                        });
                    }
                }
            }
        }
        if let Some(time) = &self.time {
            if !(crate::MIN_SPEED..=crate::MAX_SPEED).contains(&time.speed) {
                problems.push(PlanProblem::TimeSpeedOutOfRange {
                    speed: time.speed,
                    min: crate::MIN_SPEED,
                    max: crate::MAX_SPEED,
                });
            }
        }
        if problems.is_empty() {
            Ok(())
        } else {
            Err(problems)
        }
    }

    /// Drop unknown inserts, clamp known controls, and report what changed.
    ///
    /// Bypass flags and chain order are preserved. Calling this on an already
    /// clean plan returns an empty report and changes nothing.
    pub fn repair(&mut self) -> PlanRepair {
        let mut report = PlanRepair::default();
        let original = std::mem::take(&mut self.inserts);
        let mut kept = Vec::with_capacity(original.len());

        for (index, mut insert) in original.into_iter().enumerate() {
            if !is_known_effect(&insert.name) {
                report.dropped.push(DroppedEffect {
                    index,
                    name: insert.name,
                });
                continue;
            }
            let effect = insert.name.clone();
            for (control, value) in insert.controls.iter_mut() {
                if let Some((min, max)) = control_range(&effect, control) {
                    let from = *value;
                    let to = from.clamp(min, max);
                    if to != from {
                        *value = to;
                        report.clamped.push(ControlChange {
                            index,
                            effect: effect.clone(),
                            control: control.clone(),
                            from,
                            to,
                        });
                    }
                }
            }
            kept.push(insert);
        }

        self.inserts = kept;

        if let Some(geometry) = self.geometry.as_mut() {
            for (index, op) in geometry.ops.iter_mut().enumerate() {
                repair_geometry_op(index, op, &mut report.geometry_clamped);
            }
        }
        if let Some(timeline) = self.timeline.as_mut() {
            for (index, op) in timeline.ops.iter_mut().enumerate() {
                repair_timeline_op(index, op, &mut report.timeline_clamped);
            }
        }
        if let Some(time) = self.time.as_mut() {
            time.speed = time.speed.clamp(crate::MIN_SPEED, crate::MAX_SPEED);
        }

        report
    }
}

/// Build one effect from its insert, or `None` when the name is unknown.
fn build_effect(insert: &Insert) -> Option<Box<dyn Effect>> {
    let control = |name: &str, default: i64| insert.controls.get(name).copied().unwrap_or(default);
    match insert.name.as_str() {
        "grayscale" => Some(Box::new(Grayscale)),
        "mirror" => Some(Box::new(Mirror)),
        "brightness" => Some(Box::new(Brightness::new(
            control("level", 0).clamp(BRIGHTNESS_MIN, BRIGHTNESS_MAX) as i16,
        ))),
        "contrast" => Some(Box::new(Contrast::new(
            control("amount", 0).clamp(-100, 100) as i16,
            control("pivot", 128).clamp(0, 255) as u8,
        ))),
        "saturation" => Some(Box::new(Saturation::new(
            control("amount", 0).clamp(-100, 100) as i16,
        ))),
        "hue" => Some(Box::new(Hue::new(
            control("degrees", 0).clamp(-180, 180) as i16
        ))),
        "color_balance" => Some(Box::new(ColorBalance::new(
            control("low", 0).clamp(-255, 255) as i16,
            control("mid", 0).clamp(-255, 255) as i16,
            control("high", 0).clamp(-255, 255) as i16,
        ))),
        "sharpen" => Some(Box::new(Sharpen::new(
            control("amount", 0).clamp(0, 100) as u8
        ))),
        "blur" => Some(Box::new(Blur::new(control("radius", 0).clamp(0, 64) as u8))),
        "vignette" => Some(Box::new(Vignette::new(
            control("amount", 0).clamp(0, 100) as u8,
            control("radius", 50).clamp(0, 100) as u8,
        ))),
        "grain" => Some(Box::new(Grain::new(
            control("amount", 0).clamp(0, 100) as u8
        ))),
        "chroma_key" => Some(Box::new(
            ChromaKey::new(
                control("hue", 120).clamp(0, 359) as u16,
                control("tolerance", 30).clamp(0, 100) as u8,
                control("softness", 10).clamp(0, 100) as u8,
                control("min_sat", 20).clamp(0, 100) as u8,
                [
                    control("fill_r", 0).clamp(0, 255) as u8,
                    control("fill_g", 0).clamp(0, 255) as u8,
                    control("fill_b", 0).clamp(0, 255) as u8,
                ],
            )
            .with_spill(control("spill", 0).clamp(0, 100) as u8),
        )),
        "cartoon" => Some(Box::new(Cartoon::new(
            control("levels", 6).clamp(2, 64) as u8,
            control("edge", 40).clamp(0, 100) as u8,
            control("threshold", 60).clamp(0, 255) as u8,
        ))),
        "sepia" => Some(Box::new(Sepia::new(control("mix", 0).clamp(0, 100) as u8))),
        "colourize" => Some(Box::new(Colourize::new(
            control("strength", 0).clamp(0, 100) as u8,
        ))),
        "lift_gamma_gain" => Some(Box::new(LiftGammaGain::new(
            control("lift", 0).clamp(-100, 100) as i16,
            control("gamma", 0).clamp(-100, 100) as i16,
            control("gain", 0).clamp(-100, 100) as i16,
            control("temperature", 0).clamp(-100, 100) as i16,
            control("tint", 0).clamp(-100, 100) as i16,
        ))),
        "duotone" => Some(Box::new(Duotone::new(
            [
                control("shadow_r", 32).clamp(0, 255) as u8,
                control("shadow_g", 48).clamp(0, 255) as u8,
                control("shadow_b", 96).clamp(0, 255) as u8,
            ],
            [
                control("highlight_r", 240).clamp(0, 255) as u8,
                control("highlight_g", 176).clamp(0, 255) as u8,
                control("highlight_b", 112).clamp(0, 255) as u8,
            ],
            control("mix", 0).clamp(0, 100) as u8,
        ))),
        "lut" => {
            let amount = control("amount", 0).clamp(0, 100) as u8;
            let loaded = insert
                .source
                .as_deref()
                .and_then(|path| Lut3d::from_path(Path::new(path), amount).ok());
            Some(Box::new(loaded.unwrap_or_else(|| {
                Lut3d::preset(control("preset", 0).clamp(0, 4) as u8, amount)
            })))
        }
        "bloom" => Some(Box::new(Bloom::new(
            control("threshold", 200).clamp(0, 255) as u8,
            control("radius", 24).clamp(0, 64) as u8,
            control("amount", 60).clamp(0, 100) as u8,
            control("tint", 0).clamp(0, 100) as u8,
        ))),
        "lens_distortion" => Some(Box::new(LensDistortion::new(
            control("amount", 0).clamp(-100, 100) as i16,
        ))),
        "chromatic_aberration" => Some(Box::new(ChromaticAberration::new(
            control("amount", 0).clamp(0, 100) as u8,
        ))),
        "gaussian_blur" => Some(Box::new(GaussianBlur::new(
            control("radius", 0).clamp(0, 64) as u8,
        ))),
        "kawase_blur" => Some(Box::new(KawaseBlur::new(
            control("radius", 0).clamp(0, 64) as u8
        ))),
        "motion_blur" => Some(Box::new(MotionBlur::new(
            control("angle", 0).rem_euclid(360) as u16,
            control("distance", 1).clamp(1, 64) as u8,
        ))),
        "zoom_blur" => Some(Box::new(ZoomBlur::new(
            control("amount", 0).clamp(0, 100) as u8,
            control("cx", 50).clamp(0, 100) as u8,
            control("cy", 50).clamp(0, 100) as u8,
        ))),
        "unsharp" => Some(Box::new(Unsharp::new(
            control("amount", 0).clamp(0, 100) as u8,
            control("radius", 1).clamp(1, 16) as u8,
        ))),
        "film_grain" => Some(Box::new(FilmGrain::new(
            control("amount", 0).clamp(0, 100) as u8,
            control("size", 1).clamp(1, 8) as u8,
        ))),
        "glitch" => Some(Box::new(Glitch::new(
            control("amount", 0).clamp(0, 100) as u8,
            control("block", 1).clamp(1, 64) as u8,
        ))),
        "crt" => Some(Box::new(Crt::new(
            control("curvature", 0).clamp(0, 100) as u8,
            control("scanlines", 0).clamp(0, 100) as u8,
            control("mask", 0).clamp(0, 100) as u8,
            control("jitter", 0).clamp(0, 100) as u8,
        ))),
        "pixelate" => Some(Box::new(Pixelate::new(
            control("size", 1).clamp(1, 128) as u8
        ))),
        "halftone" => Some(Box::new(Halftone::new(
            control("size", 1).clamp(1, 64) as u8,
            control("mix", 0).clamp(0, 100) as u8,
        ))),
        "transform" => Some(Box::new(
            Transform2d::new(
                control("x", 0).clamp(-100, 100) as i16,
                control("y", 0).clamp(-100, 100) as i16,
                control("zoom", 100).clamp(0, 400) as u16,
                control("rotate", 0).clamp(-180, 180) as i16,
            )
            .with_anchor(
                control("anchor_x", 50).clamp(0, 100) as u8,
                control("anchor_y", 50).clamp(0, 100) as u8,
            ),
        )),
        "perspective" => Some(Box::new(Perspective::new(
            control("tl_x", 0).clamp(-100, 100) as i16,
            control("tl_y", 0).clamp(-100, 100) as i16,
            control("tr_x", 0).clamp(-100, 100) as i16,
            control("tr_y", 0).clamp(-100, 100) as i16,
            control("bl_x", 0).clamp(-100, 100) as i16,
            control("bl_y", 0).clamp(-100, 100) as i16,
            control("br_x", 0).clamp(-100, 100) as i16,
            control("br_y", 0).clamp(-100, 100) as i16,
        ))),
        "shape_mask" => Some(Box::new(ShapeMask::new(
            control("shape", 0).clamp(0, 1) as u8,
            control("x", 0).clamp(0, 100) as u8,
            control("y", 0).clamp(0, 100) as u8,
            control("width", 100).clamp(1, 100) as u8,
            control("height", 100).clamp(1, 100) as u8,
            control("feather", 0).clamp(0, 100) as u8,
            control("invert", 0).clamp(0, 1) as u8,
        ))),
        "trails" => Some(Box::new(Trails::new(
            control("count", 4).clamp(1, 16) as u8,
            control("decay", 60).clamp(0, 100) as u8,
            control("mix", 50).clamp(0, 100) as u8,
        ))),
        _ => None,
    }
}

/// The numeric controls one geometry op exposes, with their accepted range.
fn geometry_controls(op: &GeometryOp) -> Vec<(&'static str, i64, i64, i64)> {
    match op {
        GeometryOp::Crop {
            x,
            y,
            width,
            height,
        } => vec![
            ("x", i64::from(*x), 0, GEOMETRY_MAX_DIMENSION),
            ("y", i64::from(*y), 0, GEOMETRY_MAX_DIMENSION),
            ("width", i64::from(*width), 1, GEOMETRY_MAX_DIMENSION),
            ("height", i64::from(*height), 1, GEOMETRY_MAX_DIMENSION),
        ],
        GeometryOp::Scale { width, height, .. } => vec![
            ("width", i64::from(*width), 1, GEOMETRY_MAX_DIMENSION),
            ("height", i64::from(*height), 1, GEOMETRY_MAX_DIMENSION),
        ],
        GeometryOp::Rotate { turns } => vec![("turns", i64::from(*turns), 0, 3)],
    }
}

/// The numeric controls one timeline op exposes, with their accepted range.
fn timeline_controls(op: &TimelineOp) -> Vec<(&'static str, i64, i64, i64)> {
    match op {
        TimelineOp::Freeze { frames } => {
            vec![("frames", i64::from(*frames), 0, TIMELINE_MAX_FRAMES)]
        }
        TimelineOp::Crossfade { duration } => {
            vec![("duration", i64::from(*duration), 0, TIMELINE_MAX_FRAMES)]
        }
        TimelineOp::Wipe {
            feather, duration, ..
        } => vec![
            ("feather", i64::from(*feather), 0, WIPE_FEATHER_MAX),
            ("duration", i64::from(*duration), 0, TIMELINE_MAX_FRAMES),
        ],
    }
}

/// Clamp one geometry op in place, recording what moved.
fn repair_geometry_op(index: usize, op: &mut GeometryOp, report: &mut Vec<ControlChange>) {
    match op {
        GeometryOp::Crop {
            x,
            y,
            width,
            height,
        } => {
            clamp_field(index, "crop", "x", x, 0, GEOMETRY_MAX_DIMENSION, report);
            clamp_field(index, "crop", "y", y, 0, GEOMETRY_MAX_DIMENSION, report);
            clamp_field(
                index,
                "crop",
                "width",
                width,
                1,
                GEOMETRY_MAX_DIMENSION,
                report,
            );
            clamp_field(
                index,
                "crop",
                "height",
                height,
                1,
                GEOMETRY_MAX_DIMENSION,
                report,
            );
        }
        GeometryOp::Scale { width, height, .. } => {
            clamp_field(
                index,
                "scale",
                "width",
                width,
                1,
                GEOMETRY_MAX_DIMENSION,
                report,
            );
            clamp_field(
                index,
                "scale",
                "height",
                height,
                1,
                GEOMETRY_MAX_DIMENSION,
                report,
            );
        }
        GeometryOp::Rotate { turns } => {
            // Turns are modulo four by contract, so repair normalises rather
            // than clamping (five turns is one turn, not three).
            let from = i64::from(*turns);
            let to = i64::from(*turns % 4);
            if to != from {
                *turns = to as u32;
                report.push(ControlChange {
                    index,
                    effect: "rotate".to_string(),
                    control: "turns".to_string(),
                    from,
                    to,
                });
            }
        }
    }
}

/// Clamp one timeline op in place, recording what moved.
fn repair_timeline_op(index: usize, op: &mut TimelineOp, report: &mut Vec<ControlChange>) {
    match op {
        TimelineOp::Freeze { frames } => {
            clamp_field(
                index,
                "freeze",
                "frames",
                frames,
                0,
                TIMELINE_MAX_FRAMES,
                report,
            );
        }
        TimelineOp::Crossfade { duration } => {
            clamp_field(
                index,
                "crossfade",
                "duration",
                duration,
                0,
                TIMELINE_MAX_FRAMES,
                report,
            );
        }
        TimelineOp::Wipe {
            feather, duration, ..
        } => {
            clamp_field(
                index,
                "wipe",
                "feather",
                feather,
                0,
                WIPE_FEATHER_MAX,
                report,
            );
            clamp_field(
                index,
                "wipe",
                "duration",
                duration,
                0,
                TIMELINE_MAX_FRAMES,
                report,
            );
        }
    }
}

fn clamp_field(
    index: usize,
    op: &str,
    control: &str,
    value: &mut u32,
    min: i64,
    max: i64,
    report: &mut Vec<ControlChange>,
) {
    let from = i64::from(*value);
    let to = from.clamp(min, max);
    if to != from {
        *value = to as u32;
        report.push(ControlChange {
            index,
            effect: op.to_string(),
            control: control.to_string(),
            from,
            to,
        });
    }
}

/// One reason [`VideoPlan::validate`] refused a plan.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PlanProblem {
    /// The plan names an effect this slice cannot build.
    UnknownEffect {
        /// The insert's position in the original chain.
        index: usize,
        /// The name as written.
        name: String,
    },
    /// A known control is outside its meaningful range.
    ControlOutOfRange {
        /// The insert's position in the original chain.
        index: usize,
        /// The effect's wire name.
        effect: String,
        /// The control's name.
        control: String,
        /// The value as written.
        value: i64,
        /// The lowest accepted value.
        min: i64,
        /// The highest accepted value.
        max: i64,
    },
    /// A geometry control is outside its meaningful range.
    GeometryControlOutOfRange {
        /// The op's position in the geometry chain.
        index: usize,
        /// The op's wire name.
        op: String,
        /// The control's name.
        control: String,
        /// The value as written.
        value: i64,
        /// The lowest accepted value.
        min: i64,
        /// The highest accepted value.
        max: i64,
    },
    /// A timeline control is outside its meaningful range.
    TimelineControlOutOfRange {
        /// The op's position in the timeline chain.
        index: usize,
        /// The op's wire name.
        op: String,
        /// The control's name.
        control: String,
        /// The value as written.
        value: i64,
        /// The lowest accepted value.
        min: i64,
        /// The highest accepted value.
        max: i64,
    },
    /// The playback speed is outside `MIN_SPEED..=MAX_SPEED`.
    TimeSpeedOutOfRange {
        /// The speed as written.
        speed: u16,
        /// The lowest accepted speed.
        min: u16,
        /// The highest accepted speed.
        max: u16,
    },
}

impl fmt::Display for PlanProblem {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PlanProblem::UnknownEffect { index, name } => {
                write!(f, "insert {index}: unknown effect {name:?}")
            }
            PlanProblem::ControlOutOfRange {
                index,
                effect,
                control,
                value,
                min,
                max,
            } => write!(
                f,
                "insert {index}: {effect}.{control}={value} is outside {min}..={max}"
            ),
            PlanProblem::GeometryControlOutOfRange {
                index,
                op,
                control,
                value,
                min,
                max,
            } => write!(
                f,
                "geometry op {index}: {op}.{control}={value} is outside {min}..={max}"
            ),
            PlanProblem::TimelineControlOutOfRange {
                index,
                op,
                control,
                value,
                min,
                max,
            } => write!(
                f,
                "timeline op {index}: {op}.{control}={value} is outside {min}..={max}"
            ),
            PlanProblem::TimeSpeedOutOfRange { speed, min, max } => {
                write!(f, "time speed {speed} is outside {min}..={max}")
            }
        }
    }
}

/// One insert [`VideoPlan::repair`] removed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DroppedEffect {
    /// The original chain position.
    pub index: usize,
    /// The name that was dropped.
    pub name: String,
}

/// One control [`VideoPlan::repair`] clamped.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ControlChange {
    /// The original chain position.
    pub index: usize,
    /// The effect's wire name.
    pub effect: String,
    /// The control's name.
    pub control: String,
    /// The value as written.
    pub from: i64,
    /// The value after repair.
    pub to: i64,
}

/// What [`VideoPlan::repair`] changed.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PlanRepair {
    /// Inserts removed because their effect is unknown.
    pub dropped: Vec<DroppedEffect>,
    /// Controls clamped to their range.
    pub clamped: Vec<ControlChange>,
    /// Geometry controls clamped to their range.
    pub geometry_clamped: Vec<ControlChange>,
    /// Timeline controls clamped to their range.
    pub timeline_clamped: Vec<ControlChange>,
}

impl PlanRepair {
    /// True when the repair removed or changed anything.
    pub fn changed(&self) -> bool {
        !self.dropped.is_empty()
            || !self.clamped.is_empty()
            || !self.geometry_clamped.is_empty()
            || !self.timeline_clamped.is_empty()
    }

    /// True when the plan was already clean.
    pub fn is_clean(&self) -> bool {
        !self.changed()
    }
}

impl fmt::Display for PlanRepair {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if self.is_clean() {
            return write!(f, "plan needed no repair");
        }
        write!(
            f,
            "repaired plan: dropped {} insert(s), clamped {} control(s)",
            self.dropped.len(),
            self.clamped.len() + self.geometry_clamped.len() + self.timeline_clamped.len()
        )?;
        for drop in &self.dropped {
            write!(f, "; dropped {} at {}", drop.name, drop.index)?;
        }
        for change in self
            .clamped
            .iter()
            .chain(self.geometry_clamped.iter())
            .chain(self.timeline_clamped.iter())
        {
            write!(
                f,
                "; {}.{} {} -> {} at {}",
                change.effect, change.control, change.from, change.to, change.index
            )?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::WipeDirection;

    fn frame(pixel: [u8; 4]) -> Frame {
        let mut frame = Frame::new(1, 1, 0);
        frame.set_pixel(0, 0, pixel);
        frame
    }

    #[test]
    fn validate_accepts_the_three_known_effects() {
        let plan = VideoPlan::with_inserts(vec![
            Insert::new("grayscale"),
            Insert::new("mirror").with_bypass(true),
            Insert::new("brightness").with_control("level", 58),
        ]);
        assert_eq!(plan.validate(), Ok(()));
        assert_eq!(plan.names(), vec!["grayscale", "mirror", "brightness"]);
    }

    #[test]
    fn validate_reports_unknown_effects_and_out_of_range_controls() {
        let plan = VideoPlan::with_inserts(vec![
            Insert::new("sparkle"),
            Insert::new("brightness").with_control("level", 999),
            Insert::new("brightness").with_control("level", -1_000),
        ]);
        let problems = plan.validate().expect_err("the plan is invalid");
        assert_eq!(
            problems,
            vec![
                PlanProblem::UnknownEffect {
                    index: 0,
                    name: "sparkle".to_string()
                },
                PlanProblem::ControlOutOfRange {
                    index: 1,
                    effect: "brightness".to_string(),
                    control: "level".to_string(),
                    value: 999,
                    min: -255,
                    max: 255,
                },
                PlanProblem::ControlOutOfRange {
                    index: 2,
                    effect: "brightness".to_string(),
                    control: "level".to_string(),
                    value: -1_000,
                    min: -255,
                    max: 255,
                },
            ]
        );
    }

    #[test]
    fn repair_drops_unknown_effects_and_clamps_brightness() {
        let mut plan = VideoPlan::with_inserts(vec![
            Insert::new("sparkle"),
            Insert::new("brightness")
                .with_control("level", 999)
                .with_bypass(true),
            Insert::new("brightness").with_control("level", -1_000),
            Insert::new("mirror"),
        ]);

        let report = plan.repair();

        assert!(report.changed());
        assert!(!report.is_clean());
        assert_eq!(
            report.dropped,
            vec![DroppedEffect {
                index: 0,
                name: "sparkle".to_string()
            }]
        );
        assert_eq!(
            report.clamped,
            vec![
                ControlChange {
                    index: 1,
                    effect: "brightness".to_string(),
                    control: "level".to_string(),
                    from: 999,
                    to: 255,
                },
                ControlChange {
                    index: 2,
                    effect: "brightness".to_string(),
                    control: "level".to_string(),
                    from: -1_000,
                    to: -255,
                },
            ]
        );
        assert_eq!(plan.names(), vec!["brightness", "brightness", "mirror"]);
        assert_eq!(plan.inserts[0].controls["level"], 255);
        assert!(plan.inserts[0].bypass, "bypass is preserved");
        assert_eq!(plan.inserts[1].controls["level"], -255);
        assert_eq!(plan.validate(), Ok(()));
    }

    #[test]
    fn repair_is_idempotent() {
        let mut plan = VideoPlan::with_inserts(vec![
            Insert::new("sparkle"),
            Insert::new("brightness").with_control("level", 300),
        ]);
        let first = plan.repair();
        assert_eq!(first.dropped.len(), 1);
        assert_eq!(first.clamped.len(), 1);

        let second = plan.repair();
        assert!(second.is_clean());
        assert_eq!(plan.inserts.len(), 1);
        assert_eq!(plan.inserts[0].controls["level"], 255);
    }

    #[test]
    fn a_bypassed_insert_stays_in_the_plan_but_leaves_the_pipeline() {
        let plan = VideoPlan::with_inserts(vec![
            Insert::new("grayscale").with_bypass(true),
            Insert::new("brightness").with_control("level", 10),
        ]);
        let pipeline = plan.pipeline();
        assert_eq!(pipeline.len(), 1);
        assert_eq!(pipeline.names(), vec!["brightness"]);
        assert!(plan.inserts[0].bypass);

        let mut frame = frame([255, 0, 0, 255]);
        plan.apply(&mut frame);
        // Not grayscale: only the +10 brightness ran.
        assert_eq!(frame.pixel(0, 0), Some([255, 10, 10, 255]));
    }

    #[test]
    fn the_plan_runs_through_the_pipeline_in_chain_order() {
        let gray_then_bright = VideoPlan::with_inserts(vec![
            Insert::new("grayscale"),
            Insert::new("brightness").with_control("level", 10),
        ]);
        let mut a = frame([255, 0, 0, 255]);
        gray_then_bright.apply(&mut a);
        // Rec. 709 luma of pure red is 54, then +10.
        assert_eq!(a.pixel(0, 0), Some([64, 64, 64, 255]));

        let bright_then_gray = VideoPlan::with_inserts(vec![
            Insert::new("brightness").with_control("level", 10),
            Insert::new("grayscale"),
        ]);
        let mut b = frame([255, 0, 0, 255]);
        bright_then_gray.apply(&mut b);
        // [255, 10, 10] luma is 62, not 54.
        assert_eq!(b.pixel(0, 0), Some([62, 62, 62, 255]));

        assert_eq!(
            gray_then_bright.pipeline().names(),
            vec!["grayscale", "brightness"]
        );
    }

    #[test]
    fn an_unknown_insert_never_reaches_the_pipeline() {
        let plan = VideoPlan::with_inserts(vec![Insert::new("sparkle"), Insert::new("grayscale")]);
        assert_eq!(plan.pipeline().names(), vec!["grayscale"]);
    }

    #[test]
    fn brightness_without_a_level_is_the_identity() {
        let plan = VideoPlan::with_inserts(vec![Insert::new("brightness")]);
        let mut frame = frame([7, 8, 9, 10]);
        plan.apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([7, 8, 9, 10]));
    }

    #[test]
    fn an_empty_plan_is_the_identity() {
        let mut plan = VideoPlan::new();
        assert!(plan.pipeline().is_empty());
        let mut frame = frame([1, 2, 3, 4]);
        plan.apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([1, 2, 3, 4]));
        assert_eq!(plan.repair(), PlanRepair::default());
    }

    #[test]
    fn a_repair_report_reads_back_to_a_human() {
        let mut plan = VideoPlan::with_inserts(vec![
            Insert::new("sparkle"),
            Insert::new("brightness").with_control("level", 999),
        ]);
        let report = plan.repair();
        let text = report.to_string();
        assert!(text.contains("sparkle"));
        assert!(text.contains("brightness.level 999 -> 255"));
        assert_eq!(PlanRepair::default().to_string(), "plan needed no repair");
    }

    #[test]
    fn validate_accepts_the_full_pixel_catalogue() {
        let plan = VideoPlan::with_inserts(vec![
            Insert::new("contrast")
                .with_control("amount", 40)
                .with_control("pivot", 128),
            Insert::new("saturation").with_control("amount", -100),
            Insert::new("hue").with_control("degrees", -180),
            Insert::new("color_balance")
                .with_control("low", -255)
                .with_control("mid", 0)
                .with_control("high", 255),
            Insert::new("sharpen").with_control("amount", 100),
            Insert::new("blur").with_control("radius", 64),
            Insert::new("vignette")
                .with_control("amount", 100)
                .with_control("radius", 100),
            Insert::new("grain").with_control("amount", 100),
        ]);
        assert_eq!(plan.validate(), Ok(()));
        assert_eq!(plan.pipeline().names().len(), 8);
    }

    #[test]
    fn repair_clamps_a_control_on_any_known_effect() {
        let mut plan = VideoPlan::with_inserts(vec![
            Insert::new("blur").with_control("radius", 999),
            Insert::new("contrast").with_control("pivot", -5),
            Insert::new("hue").with_control("degrees", 720),
            Insert::new("saturation").with_control("amount", -1_000),
        ]);

        let report = plan.repair();

        assert_eq!(report.dropped, Vec::new());
        assert_eq!(
            report.clamped,
            vec![
                ControlChange {
                    index: 0,
                    effect: "blur".to_string(),
                    control: "radius".to_string(),
                    from: 999,
                    to: 64,
                },
                ControlChange {
                    index: 1,
                    effect: "contrast".to_string(),
                    control: "pivot".to_string(),
                    from: -5,
                    to: 0,
                },
                ControlChange {
                    index: 2,
                    effect: "hue".to_string(),
                    control: "degrees".to_string(),
                    from: 720,
                    to: 180,
                },
                ControlChange {
                    index: 3,
                    effect: "saturation".to_string(),
                    control: "amount".to_string(),
                    from: -1_000,
                    to: -100,
                },
            ]
        );
        assert_eq!(plan.validate(), Ok(()));
    }

    #[test]
    fn an_unknown_control_is_ignored_by_validate_and_repair() {
        let mut plan = VideoPlan::with_inserts(vec![Insert::new("blur")
            .with_control("radius", 8)
            .with_control("from_a_newer_pedal", 999)]);
        assert_eq!(plan.validate(), Ok(()));
        assert!(plan.repair().is_clean());
        assert_eq!(plan.inserts[0].controls["from_a_newer_pedal"], 999);
    }

    /// A plan with one representative insert for every supported effect.
    ///
    /// The catalogue is the pedalboard's promise: a name in `SUPPORTED_EFFECTS`
    /// must build, validate and run. The controls here are deliberately
    /// non-neutral so each builder exercises its real path, and `trails` is
    /// included because it is the one effect with internal history.
    fn every_effect_plan() -> VideoPlan {
        let inserts = vec![
            Insert::new("grayscale"),
            Insert::new("mirror"),
            Insert::new("brightness").with_control("level", 12),
            Insert::new("contrast")
                .with_control("amount", 10)
                .with_control("pivot", 128),
            Insert::new("saturation").with_control("amount", 20),
            Insert::new("hue").with_control("degrees", 15),
            Insert::new("color_balance")
                .with_control("low", -4)
                .with_control("mid", 2)
                .with_control("high", 6),
            Insert::new("sharpen").with_control("amount", 20),
            Insert::new("blur").with_control("radius", 2),
            Insert::new("vignette")
                .with_control("amount", 10)
                .with_control("radius", 50),
            Insert::new("grain").with_control("amount", 4),
            Insert::new("chroma_key")
                .with_control("hue", 120)
                .with_control("tolerance", 30)
                .with_control("softness", 10)
                .with_control("min_sat", 20)
                .with_control("spill", 40),
            Insert::new("cartoon")
                .with_control("levels", 6)
                .with_control("edge", 40)
                .with_control("threshold", 60),
            Insert::new("sepia").with_control("mix", 50),
            Insert::new("colourize").with_control("strength", 20),
            Insert::new("lift_gamma_gain")
                .with_control("lift", 5)
                .with_control("gamma", -5)
                .with_control("gain", 5)
                .with_control("temperature", 10)
                .with_control("tint", -10),
            Insert::new("duotone")
                .with_control("shadow_r", 32)
                .with_control("shadow_g", 48)
                .with_control("shadow_b", 96)
                .with_control("highlight_r", 240)
                .with_control("highlight_g", 176)
                .with_control("highlight_b", 112)
                .with_control("mix", 60),
            Insert::new("lut")
                .with_control("preset", 1)
                .with_control("amount", 80),
            Insert::new("bloom")
                .with_control("threshold", 180)
                .with_control("radius", 2)
                .with_control("amount", 40)
                .with_control("tint", 30),
            Insert::new("lens_distortion").with_control("amount", 20),
            Insert::new("chromatic_aberration").with_control("amount", 30),
            Insert::new("gaussian_blur").with_control("radius", 2),
            Insert::new("kawase_blur").with_control("radius", 2),
            Insert::new("motion_blur")
                .with_control("angle", 45)
                .with_control("distance", 4),
            Insert::new("zoom_blur")
                .with_control("amount", 30)
                .with_control("cx", 50)
                .with_control("cy", 50),
            Insert::new("unsharp")
                .with_control("amount", 40)
                .with_control("radius", 2),
            Insert::new("film_grain")
                .with_control("amount", 20)
                .with_control("size", 2),
            Insert::new("glitch")
                .with_control("amount", 30)
                .with_control("block", 4),
            Insert::new("crt")
                .with_control("curvature", 20)
                .with_control("scanlines", 20)
                .with_control("mask", 20)
                .with_control("jitter", 10),
            Insert::new("pixelate").with_control("size", 2),
            Insert::new("halftone")
                .with_control("size", 2)
                .with_control("mix", 50),
            Insert::new("transform")
                .with_control("x", 5)
                .with_control("y", -5)
                .with_control("zoom", 110)
                .with_control("rotate", 5)
                .with_control("anchor_x", 40)
                .with_control("anchor_y", 60),
            Insert::new("perspective")
                .with_control("tl_x", 5)
                .with_control("tl_y", 0)
                .with_control("tr_x", -5)
                .with_control("tr_y", 0)
                .with_control("bl_x", 0)
                .with_control("bl_y", -5)
                .with_control("br_x", 0)
                .with_control("br_y", 5),
            Insert::new("shape_mask")
                .with_control("shape", 1)
                .with_control("x", 10)
                .with_control("y", 10)
                .with_control("width", 80)
                .with_control("height", 80)
                .with_control("feather", 20)
                .with_control("invert", 0),
            Insert::new("trails")
                .with_control("count", 3)
                .with_control("decay", 60)
                .with_control("mix", 50),
        ];
        VideoPlan::with_inserts(inserts)
    }

    #[test]
    fn every_effect_preserves_shape_and_pts_so_audio_stays_in_sync() {
        // The engine follows the audio master clock by comparing each frame's
        // own `pts`; an effect that changed the timestamp or the picture size
        // could drift the picture against the sound. This test is the contract
        // the whole pedalboard leans on, run over the full catalogue.
        let plan = every_effect_plan();
        assert_eq!(plan.names().len(), SUPPORTED_EFFECTS.len());
        assert_eq!(plan.validate(), Ok(()));
        let pipeline = plan.pipeline();
        assert_eq!(pipeline.len(), SUPPORTED_EFFECTS.len());

        // 6x4 visible pixels with a 4-byte pad on every row, so a write into
        // the padding would show up below.
        let width = 6u32;
        let height = 4u32;
        let stride = width as usize * 4 + 4;
        let mut data = vec![0u8; stride * height as usize];
        for y in 0..height as usize {
            for x in 0..width as usize {
                let at = y * stride + x * 4;
                data[at] = (x * 40) as u8;
                data[at + 1] = (y * 60) as u8;
                data[at + 2] = ((x + y) * 20) as u8;
                data[at + 3] = 200;
            }
            // Poison the padding: an effect must leave it alone.
            for pad in width as usize * 4..stride {
                data[y * stride + pad] = 0xAB;
            }
        }
        let mut frame = Frame::from_rgba(width, height, stride, 123_456_789, data.clone())
            .expect("a padded frame");

        pipeline.apply(&mut frame);

        assert_eq!(frame.width(), width, "an effect changed the width");
        assert_eq!(frame.height(), height, "an effect changed the height");
        assert_eq!(frame.stride(), stride, "an effect changed the stride");
        assert_eq!(frame.pts(), 123_456_789, "an effect changed the pts");
        for y in 0..height as usize {
            for pad in width as usize * 4..stride {
                assert_eq!(
                    frame.data()[y * stride + pad],
                    0xAB,
                    "an effect wrote into row padding at y={y}"
                );
            }
        }
    }

    #[test]
    fn toggling_every_effect_off_and_on_keeps_the_timestamp() {
        // A footswitch is a bypass bit, not a new timeline: rebuilding the
        // chain off and on must leave the frame's pts where it was.
        let mut on = every_effect_plan();
        let mut frame = Frame::new(4, 3, 42);
        on.apply(&mut frame);
        assert_eq!(frame.pts(), 42);

        for insert in on.inserts.iter_mut() {
            insert.bypass = true;
        }
        on.apply(&mut frame);
        assert_eq!(frame.pts(), 42);
        assert_eq!(on.pipeline().len(), 0);

        for insert in on.inserts.iter_mut() {
            insert.bypass = false;
        }
        on.apply(&mut frame);
        assert_eq!(frame.pts(), 42);
        assert_eq!(on.pipeline().len(), SUPPORTED_EFFECTS.len());
    }

    #[test]
    fn the_new_effects_build_and_run_from_a_plan() {
        // Saturation at -100 is exactly the grayscale luma, through the plan.
        let plan =
            VideoPlan::with_inserts(vec![Insert::new("saturation").with_control("amount", -100)]);
        let mut saturated = frame([255, 0, 0, 255]);
        plan.apply(&mut saturated);
        assert_eq!(saturated.pixel(0, 0), Some([54, 54, 54, 255]));

        // Contrast at 0 and hue at 0 are the identity.
        let identity = VideoPlan::with_inserts(vec![
            Insert::new("contrast").with_control("amount", 0),
            Insert::new("hue").with_control("degrees", 0),
        ]);
        let mut plain = frame([12, 34, 56, 78]);
        identity.apply(&mut plain);
        assert_eq!(plain.pixel(0, 0), Some([12, 34, 56, 78]));
    }

    #[test]
    fn a_lut_insert_reads_a_cube_file_and_a_bad_path_falls_back() {
        // The `.cube` path is the pedalboard's file LUT. A good file is used;
        // a missing or malformed one leaves the insert's preset look in place
        // instead of dropping the pedal.
        let dir = std::env::temp_dir().join(format!(
            "jawn-lut-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_nanos())
                .unwrap_or(0)
        ));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let identity = dir.join("identity.cube");
        // A 2x2x2 identity cube: red varies fastest, then green, then blue.
        let mut cube =
            String::from("TITLE \"identity\"\nLUT_3D_SIZE 2\nDOMAIN_MIN 0 0 0\nDOMAIN_MAX 1 1 1\n");
        for b in 0..2 {
            for g in 0..2 {
                for r in 0..2 {
                    cube.push_str(&format!("{} {} {}\n", r, g, b));
                }
            }
        }
        std::fs::write(&identity, cube).expect("write cube");

        let mut frame = Frame::new(2, 1, 9);
        frame.set_pixel(0, 0, [0, 0, 0, 255]);
        frame.set_pixel(1, 0, [255, 128, 64, 255]);
        let before = [frame.pixel(0, 0), frame.pixel(1, 0)];

        let plan = VideoPlan::with_inserts(vec![Insert::new("lut")
            .with_control("amount", 100)
            .with_control("preset", 1)
            .with_source(identity.to_string_lossy().to_string())]);
        assert_eq!(plan.validate(), Ok(()));
        plan.apply(&mut frame);
        assert_eq!([frame.pixel(0, 0), frame.pixel(1, 0)], before);
        assert_eq!(frame.pts(), 9);

        // A path that does not exist cannot fail the plan: the preset runs.
        let missing = VideoPlan::with_inserts(vec![Insert::new("lut")
            .with_control("amount", 100)
            .with_control("preset", 1)
            .with_source(dir.join("nope.cube").to_string_lossy().to_string())]);
        let mut other = Frame::new(2, 1, 9);
        other.set_pixel(0, 0, [0, 0, 0, 255]);
        other.set_pixel(1, 0, [255, 255, 255, 255]);
        missing.apply(&mut other);
        assert_eq!(other.pts(), 9);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_plan_carries_geometry_and_timeline_alongside_its_inserts() {
        let mut plan = VideoPlan::with_inserts(vec![Insert::new("grayscale")]);
        plan.push_geometry(GeometryOp::Crop {
            x: 0,
            y: 0,
            width: 2,
            height: 2,
        });
        plan.push_timeline(TimelineOp::Freeze { frames: 2 });

        assert_eq!(plan.names(), vec!["grayscale"]);
        assert_eq!(plan.geometry_names(), vec!["crop"]);
        assert_eq!(plan.timeline_names(), vec!["freeze"]);
        assert_eq!(plan.validate(), Ok(()));
        assert_eq!(
            plan.geometry
                .as_ref()
                .expect("geometry")
                .output_dimensions(4, 4),
            Ok((2, 2))
        );

        let built = VideoPlan::new()
            .with_geometry(GeometryPlan::new())
            .with_timeline(TimelinePlan::new());
        assert_eq!(built.geometry_names(), Vec::<&str>::new());
        assert_eq!(built.timeline_names(), Vec::<&str>::new());
    }

    #[test]
    fn validate_and_repair_cover_geometry_and_timeline_controls() {
        let mut plan = VideoPlan::new()
            .with_geometry(GeometryPlan {
                ops: vec![GeometryOp::Crop {
                    x: 99_999,
                    y: 0,
                    width: 0,
                    height: 4,
                }],
            })
            .with_timeline(TimelinePlan {
                ops: vec![
                    TimelineOp::Freeze { frames: 999_999 },
                    TimelineOp::Wipe {
                        direction: WipeDirection::Left,
                        feather: 9_999,
                        duration: 4,
                    },
                ],
            });

        let problems = plan.validate().expect_err("the plan is invalid");
        assert_eq!(problems.len(), 4, "problems: {problems:?}");

        let report = plan.repair();
        assert_eq!(report.dropped, Vec::new());
        assert_eq!(report.geometry_clamped.len(), 2);
        assert_eq!(report.timeline_clamped.len(), 2);
        assert!(report.changed());
        assert_eq!(plan.validate(), Ok(()));

        let geometry = plan.geometry.as_ref().expect("geometry");
        assert_eq!(
            geometry.ops[0],
            GeometryOp::Crop {
                x: 16_384,
                y: 0,
                width: 1,
                height: 4,
            }
        );
        let timeline = plan.timeline.as_ref().expect("timeline");
        assert_eq!(timeline.ops[0], TimelineOp::Freeze { frames: 100_000 });
        match &timeline.ops[1] {
            TimelineOp::Wipe { feather, .. } => assert_eq!(*feather, 4_096),
            other => panic!("expected a wipe, got {other:?}"),
        }
    }

    #[test]
    fn repair_normalises_rotate_turns_modulo_four() {
        let mut plan = VideoPlan::new().with_geometry(GeometryPlan {
            ops: vec![GeometryOp::Rotate { turns: 5 }],
        });
        let report = plan.repair();
        assert_eq!(report.geometry_clamped.len(), 1);
        assert_eq!(
            plan.geometry.as_ref().expect("geometry").ops[0],
            GeometryOp::Rotate { turns: 1 }
        );
        assert_eq!(plan.validate(), Ok(()));
    }

    #[test]
    fn chroma_key_and_cartoon_are_registered_with_their_ranges() {
        for name in ["chroma_key", "cartoon"] {
            assert!(SUPPORTED_EFFECTS.contains(&name), "{name} is supported");
            assert!(is_known_effect(name));
        }
        for (effect, control, min, max) in [
            ("chroma_key", "hue", 0, 359),
            ("chroma_key", "tolerance", 0, 100),
            ("chroma_key", "softness", 0, 100),
            ("chroma_key", "min_sat", 0, 100),
            ("chroma_key", "fill_r", 0, 255),
            ("chroma_key", "fill_g", 0, 255),
            ("chroma_key", "fill_b", 0, 255),
            ("cartoon", "levels", 2, 64),
            ("cartoon", "edge", 0, 100),
            ("cartoon", "threshold", 0, 255),
        ] {
            assert_eq!(
                control_range(effect, control),
                Some((min, max)),
                "{effect}.{control}"
            );
        }
    }

    #[test]
    fn build_effect_builds_chroma_key_and_cartoon_with_defaults() {
        for name in ["chroma_key", "cartoon"] {
            let effect = build_effect(&Insert::new(name)).expect("known effect builds");
            assert_eq!(effect.name(), name);
        }
    }

    #[test]
    fn repair_clamps_chroma_key_and_cartoon_controls() {
        let mut plan = VideoPlan::with_inserts(vec![
            Insert::new("chroma_key")
                .with_control("hue", 999)
                .with_control("tolerance", -5)
                .with_control("min_sat", 500)
                .with_control("fill_r", 300),
            Insert::new("cartoon")
                .with_control("levels", 1)
                .with_control("edge", -1)
                .with_control("threshold", 500),
        ]);

        let report = plan.repair();
        assert_eq!(report.dropped, Vec::new());
        assert_eq!(report.clamped.len(), 7);

        let chroma = &plan.inserts[0].controls;
        assert_eq!(chroma["hue"], 359);
        assert_eq!(chroma["tolerance"], 0);
        assert_eq!(chroma["min_sat"], 100);
        assert_eq!(chroma["fill_r"], 255);

        let cartoon = &plan.inserts[1].controls;
        assert_eq!(cartoon["levels"], 2);
        assert_eq!(cartoon["edge"], 0);
        assert_eq!(cartoon["threshold"], 255);

        assert_eq!(plan.validate(), Ok(()));
        assert_eq!(plan.pipeline().names(), vec!["chroma_key", "cartoon"]);
    }

    #[test]
    fn sepia_and_colourize_are_registered_with_their_ranges() {
        for name in ["sepia", "colourize"] {
            assert!(SUPPORTED_EFFECTS.contains(&name), "{name} is supported");
            assert!(is_known_effect(name));
        }
        for (effect, control, min, max) in
            [("sepia", "mix", 0, 100), ("colourize", "strength", 0, 100)]
        {
            assert_eq!(
                control_range(effect, control),
                Some((min, max)),
                "{effect}.{control}"
            );
        }
    }

    #[test]
    fn build_effect_builds_sepia_and_colourize_with_defaults() {
        for name in ["sepia", "colourize"] {
            let effect = build_effect(&Insert::new(name)).expect("known effect builds");
            assert_eq!(effect.name(), name);
        }
    }

    #[test]
    fn repair_clamps_sepia_and_colourize_controls() {
        let mut plan = VideoPlan::with_inserts(vec![
            Insert::new("sepia").with_control("mix", 500),
            Insert::new("colourize").with_control("strength", -5),
        ]);

        let report = plan.repair();
        assert_eq!(report.dropped, Vec::new());
        assert_eq!(report.clamped.len(), 2);
        assert_eq!(plan.inserts[0].controls["mix"], 100);
        assert_eq!(plan.inserts[1].controls["strength"], 0);
        assert_eq!(plan.validate(), Ok(()));
        assert_eq!(plan.pipeline().names(), vec!["sepia", "colourize"]);
    }
}
