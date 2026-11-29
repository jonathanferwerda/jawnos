//! A video plan: the ordered insert list, validated and repaired on read.
//!
//! The shape mirrors the audio plan's inserts (`engine/src/plan.rs`): a wire
//! name, a bypass flag, and a control map whose keys are the knobs the effect
//! understands. The order of the list is the chain order, applied left to
//! right; a bypassed insert stays in the list and in the plan's report but is
//! skipped when the [`Pipeline`] is built, so a later `param` can open it
//! without rebuilding the plan (`docs/video-engine.md` §4.2, §4.5).
//!
//! This slice implements the three effects the crate already carries —
//! `grayscale`, `mirror` and `brightness` — and the repair rules around them.
//! The rest of the catalogue (§5.2) arrives as effect implementations, not as
//! a different plan shape.
//!
//! No JSON parser is here yet. The engine `video` command will read the wire
//! form described in the design note and build these structs; the validation
//! and repair below are what that reader must call.

use std::collections::BTreeMap;
use std::fmt;

use crate::{Brightness, Effect, Frame, Grayscale, Mirror, Pipeline};

/// The effect names this slice can build.
pub const SUPPORTED_EFFECTS: &[&str] = &["grayscale", "mirror", "brightness"];

/// True when this slice has an implementation for `name`.
pub fn is_known_effect(name: &str) -> bool {
    SUPPORTED_EFFECTS.contains(&name)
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

/// One insert in the plan.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Insert {
    /// The wire name, for example `brightness`.
    pub name: String,
    /// Keep the insert in the chain but out of the signal path.
    pub bypass: bool,
    /// The insert's knobs, keyed by the control name the effect reads.
    pub controls: BTreeMap<String, i64>,
}

impl Insert {
    /// A non-bypassed insert with no controls.
    pub fn new(name: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            bypass: false,
            controls: BTreeMap::new(),
        }
    }

    /// Set one control, builder style.
    pub fn with_control(mut self, name: impl Into<String>, value: i64) -> Self {
        self.controls.insert(name.into(), value);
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
}

impl VideoPlan {
    /// An empty plan: the identity.
    pub fn new() -> Self {
        Self::default()
    }

    /// A plan over an existing insert list.
    pub fn with_inserts(inserts: Vec<Insert>) -> Self {
        Self { inserts }
    }

    /// Append one insert, builder style.
    pub fn push(&mut self, insert: Insert) -> &mut Self {
        self.inserts.push(insert);
        self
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
            if insert.name == "brightness" {
                if let Some(&value) = insert.controls.get("level") {
                    if !(BRIGHTNESS_MIN..=BRIGHTNESS_MAX).contains(&value) {
                        problems.push(PlanProblem::ControlOutOfRange {
                            index,
                            effect: insert.name.clone(),
                            control: "level".to_string(),
                            value,
                            min: BRIGHTNESS_MIN,
                            max: BRIGHTNESS_MAX,
                        });
                    }
                }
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
            if insert.name == "brightness" {
                if let Some(level) = insert.controls.get_mut("level") {
                    let from = *level;
                    let to = from.clamp(BRIGHTNESS_MIN, BRIGHTNESS_MAX);
                    if to != from {
                        *level = to;
                        report.clamped.push(ControlChange {
                            index,
                            effect: insert.name.clone(),
                            control: "level".to_string(),
                            from,
                            to,
                        });
                    }
                }
            }
            kept.push(insert);
        }

        self.inserts = kept;
        report
    }
}

/// Build one effect from its insert, or `None` when the name is unknown.
fn build_effect(insert: &Insert) -> Option<Box<dyn Effect>> {
    match insert.name.as_str() {
        "grayscale" => Some(Box::new(Grayscale)),
        "mirror" => Some(Box::new(Mirror)),
        "brightness" => {
            let level = insert.controls.get("level").copied().unwrap_or(0);
            Some(Box::new(Brightness::new(
                level.clamp(BRIGHTNESS_MIN, BRIGHTNESS_MAX) as i16,
            )))
        }
        _ => None,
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
}

impl PlanRepair {
    /// True when the repair removed or changed anything.
    pub fn changed(&self) -> bool {
        !self.dropped.is_empty() || !self.clamped.is_empty()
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
            self.clamped.len()
        )?;
        for drop in &self.dropped {
            write!(f, "; dropped {} at {}", drop.name, drop.index)?;
        }
        for change in &self.clamped {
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
            Insert::new("sharpen"),
            Insert::new("brightness").with_control("level", 999),
            Insert::new("brightness").with_control("level", -1_000),
        ]);
        let problems = plan.validate().expect_err("the plan is invalid");
        assert_eq!(
            problems,
            vec![
                PlanProblem::UnknownEffect {
                    index: 0,
                    name: "sharpen".to_string()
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
            Insert::new("sharpen"),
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
                name: "sharpen".to_string()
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
            Insert::new("sharpen"),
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
        let plan = VideoPlan::with_inserts(vec![
            Insert::new("sharpen"),
            Insert::new("grayscale"),
        ]);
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
            Insert::new("sharpen"),
            Insert::new("brightness").with_control("level", 999),
        ]);
        let report = plan.repair();
        let text = report.to_string();
        assert!(text.contains("sharpen"));
        assert!(text.contains("brightness.level 999 -> 255"));
        assert_eq!(PlanRepair::default().to_string(), "plan needed no repair");
    }
}
