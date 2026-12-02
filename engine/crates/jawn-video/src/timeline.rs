//! Timeline: the stage that needs the previous frame.
//!
//! The stateless [`Effect`](crate::Effect) contract cannot hold a frame, so
//! `freeze`, `crossfade` and `wipe` live here in a stateful
//! [`TimelineStage`]. This is a **frame-to-frame temporal blend**, not a
//! multi-clip timeline: there are no clip boundaries, cuts or tracks. The
//! stage starts a transition when its first frame arrives and runs it for the
//! declared number of frames; after that it is a passthrough.
//!
//! [`TimelineStage::apply`] returns `None` to mean "hold the previous frame".
//! The worker owns the last frame it wrote and repeats it, so the stage never
//! clones a frame just to hold it. A crossfade or wipe whose anchor has a
//! different shape from the current frame falls back to the current frame
//! rather than blending incomparable buffers.
//!
//! All arithmetic is integer. `feather` is a width in pixels at the wipe edge.
//! A wipe's `duration` is an optional extra control (default `1`): the catalogue
//! names `direction` and `feather`, and the transition needs a length as well.

use crate::{Frame, FrameContext};

/// The direction a wipe's edge travels.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WipeDirection {
    /// The new frame enters from the left.
    Left,
    /// The new frame enters from the right.
    Right,
    /// The new frame enters from the top.
    Up,
    /// The new frame enters from the bottom.
    Down,
}

impl WipeDirection {
    /// Parse the wire name used by the plan.
    pub fn from_wire(name: &str) -> Option<Self> {
        match name {
            "left" => Some(WipeDirection::Left),
            "right" => Some(WipeDirection::Right),
            "up" => Some(WipeDirection::Up),
            "down" => Some(WipeDirection::Down),
            _ => None,
        }
    }

    /// Parse the numeric control form (`0` left, `1` right, `2` up, `3` down).
    pub fn from_control(value: i64) -> Option<Self> {
        match value {
            0 => Some(WipeDirection::Left),
            1 => Some(WipeDirection::Right),
            2 => Some(WipeDirection::Up),
            3 => Some(WipeDirection::Down),
            _ => None,
        }
    }

    /// The wire name this direction writes.
    pub const fn as_str(self) -> &'static str {
        match self {
            WipeDirection::Left => "left",
            WipeDirection::Right => "right",
            WipeDirection::Up => "up",
            WipeDirection::Down => "down",
        }
    }
}

/// One timeline operation.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TimelineOp {
    /// Repeat the first frame for `frames` output frames, then pass through.
    Freeze {
        /// Output frames to hold, including the first.
        frames: u32,
    },
    /// Blend the frame at the start of the run into the current frame.
    Crossfade {
        /// Frames over which the blend reaches the current frame.
        duration: u32,
    },
    /// Reveal the current frame across a moving edge.
    Wipe {
        /// Which edge the reveal starts from.
        direction: WipeDirection,
        /// Soft-edge width in pixels; zero is a hard cut.
        feather: u32,
        /// Frames over which the edge crosses the frame.
        duration: u32,
    },
}

impl TimelineOp {
    /// The wire name shared by the plan and the status line.
    pub const fn name(&self) -> &'static str {
        match self {
            TimelineOp::Freeze { .. } => "freeze",
            TimelineOp::Crossfade { .. } => "crossfade",
            TimelineOp::Wipe { .. } => "wipe",
        }
    }
}

/// An ordered timeline chain. Empty is a passthrough.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct TimelinePlan {
    /// The ops in chain order.
    pub ops: Vec<TimelineOp>,
}

impl TimelinePlan {
    /// An empty plan.
    pub fn new() -> Self {
        Self::default()
    }

    /// Append one op, builder style.
    pub fn push(&mut self, op: TimelineOp) -> &mut Self {
        self.ops.push(op);
        self
    }

    /// How many ops run.
    pub fn len(&self) -> usize {
        self.ops.len()
    }

    /// True when the chain changes nothing.
    pub fn is_empty(&self) -> bool {
        self.ops.is_empty()
    }

    /// The op names in chain order.
    pub fn names(&self) -> Vec<&'static str> {
        self.ops.iter().map(TimelineOp::name).collect()
    }
}

/// Per-op state carried across frames.
#[derive(Default)]
struct OpState {
    /// The frame a crossfade or wipe blends from.
    anchor: Option<Frame>,
    /// The frame index at which the transition started.
    start_index: Option<u64>,
}

/// A live timeline chain. One stage per run, because it remembers frames.
pub struct TimelineStage {
    ops: Vec<TimelineOp>,
    states: Vec<OpState>,
}

impl TimelineStage {
    /// Build a stage over a plan.
    pub fn new(plan: TimelinePlan) -> Self {
        Self::from_ops(plan.ops)
    }

    /// Build a stage over an op list.
    pub fn from_ops(ops: Vec<TimelineOp>) -> Self {
        let states = ops.iter().map(|_| OpState::default()).collect();
        Self { ops, states }
    }

    /// How many ops run.
    pub fn len(&self) -> usize {
        self.ops.len()
    }

    /// True when the stage is a passthrough.
    pub fn is_empty(&self) -> bool {
        self.ops.is_empty()
    }

    /// The op names in chain order.
    pub fn names(&self) -> Vec<&'static str> {
        self.ops.iter().map(TimelineOp::name).collect()
    }

    /// Apply the chain to one frame.
    ///
    /// `None` means the previous output frame should be held; the caller owns
    /// that frame. An empty stage returns the frame unchanged.
    pub fn apply(&mut self, frame: Frame, context: &FrameContext) -> Option<Frame> {
        let mut current = frame;
        for (op, state) in self.ops.iter().zip(self.states.iter_mut()) {
            current = apply_op(op, state, current, context)?;
        }
        Some(current)
    }
}

fn apply_op(
    op: &TimelineOp,
    state: &mut OpState,
    frame: Frame,
    context: &FrameContext,
) -> Option<Frame> {
    match op {
        TimelineOp::Freeze { frames } => {
            if *frames == 0 {
                return Some(frame);
            }
            let start = match state.start_index {
                Some(start) => start,
                None => {
                    state.start_index = Some(context.frame_index);
                    context.frame_index
                }
            };
            let elapsed = context.frame_index.saturating_sub(start);
            if elapsed == 0 || elapsed >= u64::from(*frames) {
                Some(frame)
            } else {
                // The caller repeats the frame it already wrote.
                None
            }
        }
        TimelineOp::Crossfade { duration } => {
            let Some((anchor, passed, duration)) = transition(state, &frame, context, *duration)
            else {
                return Some(frame);
            };
            if passed >= duration {
                return Some(frame);
            }
            let weight = (passed * 255 / duration) as u8;
            Some(blend_frames(anchor, &frame, weight))
        }
        TimelineOp::Wipe {
            direction,
            feather,
            duration,
        } => {
            let Some((anchor, passed, duration)) = transition(state, &frame, context, *duration)
            else {
                return Some(frame);
            };
            if passed >= duration {
                return Some(frame);
            }
            Some(wipe_frames(
                anchor, &frame, *direction, *feather, passed, duration,
            ))
        }
    }
}

/// Establish or continue a transition.
///
/// Returns the anchor frame, the number of frames passed, and the duration.
/// On the first frame (or when the shape changed) it stores the current frame
/// as the anchor and reports zero progress.
fn transition<'a>(
    state: &'a mut OpState,
    frame: &Frame,
    context: &FrameContext,
    duration: u32,
) -> Option<(&'a Frame, u64, u64)> {
    if duration == 0 {
        return None;
    }
    let starts = state.anchor.is_none()
        || state
            .anchor
            .as_ref()
            .map(|anchor| anchor.width() != frame.width() || anchor.height() != frame.height())
            .unwrap_or(true);
    if starts {
        state.anchor = Some(frame.clone());
        state.start_index = Some(context.frame_index);
        return state
            .anchor
            .as_ref()
            .map(|anchor| (anchor, 0, u64::from(duration)));
    }
    let start = state.start_index.unwrap_or(context.frame_index);
    let passed = context
        .frame_index
        .saturating_sub(start)
        .min(u64::from(duration));
    state
        .anchor
        .as_ref()
        .map(|anchor| (anchor, passed, u64::from(duration)))
}

/// Blend `current` over `anchor`; weight 0 is the anchor, 255 the current frame.
pub(crate) fn blend_frames(anchor: &Frame, current: &Frame, weight: u8) -> Frame {
    blend_frames_mode(anchor, current, weight, BlendMode::Normal)
}

/// How two pictures combine: an ordinary crossfade or a standard math mode.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum BlendMode {
    /// The ordinary weighted crossfade.
    #[default]
    Normal,
    /// Darken: `from * to`.
    Multiply,
    /// Lighten: `1 - (1-from) * (1-to)`.
    Screen,
    /// Contrast-preserving multiply/screen, keyed on the outgoing picture.
    Overlay,
    /// Additive, saturated at white.
    Add,
    /// Absolute difference.
    Difference,
}

impl BlendMode {
    /// Parse the switch's or the plan's wire name.
    pub fn from_wire(name: &str) -> Option<Self> {
        match name {
            "normal" | "fade" => Some(BlendMode::Normal),
            "multiply" => Some(BlendMode::Multiply),
            "screen" => Some(BlendMode::Screen),
            "overlay" => Some(BlendMode::Overlay),
            "add" => Some(BlendMode::Add),
            "difference" => Some(BlendMode::Difference),
            _ => None,
        }
    }

    /// The wire name.
    pub const fn as_str(self) -> &'static str {
        match self {
            BlendMode::Normal => "normal",
            BlendMode::Multiply => "multiply",
            BlendMode::Screen => "screen",
            BlendMode::Overlay => "overlay",
            BlendMode::Add => "add",
            BlendMode::Difference => "difference",
        }
    }

    /// The combined channel value before the transition weight is applied.
    fn channel(self, from: u8, to: u8) -> u32 {
        let from = u32::from(from);
        let to = u32::from(to);
        match self {
            BlendMode::Normal => to,
            BlendMode::Multiply => (from * to + 127) / 255,
            BlendMode::Screen => 255 - ((255 - from) * (255 - to) + 127) / 255,
            BlendMode::Overlay => {
                if from < 128 {
                    (2 * from * to + 127) / 255
                } else {
                    255 - (2 * (255 - from) * (255 - to) + 127) / 255
                }
            }
            BlendMode::Add => (from + to).min(255),
            BlendMode::Difference => from.abs_diff(to),
        }
    }
}

/// Blend `current` over `anchor` with one of the standard math modes.
pub(crate) fn blend_frames_mode(
    anchor: &Frame,
    current: &Frame,
    weight: u8,
    mode: BlendMode,
) -> Frame {
    let mut output = anchor.clone();
    output.set_pts(current.pts());
    for y in 0..current.height() {
        for x in 0..current.width() {
            if let (Some(from), Some(to)) = (anchor.pixel(x, y), current.pixel(x, y)) {
                output.set_pixel(x, y, blend_pixel_mode(from, to, weight, mode));
            }
        }
    }
    output
}

fn blend_pixel_mode(from: [u8; 4], to: [u8; 4], weight: u8, mode: BlendMode) -> [u8; 4] {
    let weight = u32::from(weight);
    let inverse = 255 - weight;
    let mix = |a: u8, combined: u32| -> u8 {
        ((u32::from(a) * inverse + combined * weight + 127) / 255) as u8
    };
    [
        mix(from[0], mode.channel(from[0], to[0])),
        mix(from[1], mode.channel(from[1], to[1])),
        mix(from[2], mode.channel(from[2], to[2])),
        // Alpha is coverage, not colour: it always crossfades.
        blend_pixel(from, to, weight as u8)[3],
    ]
}

fn blend_pixel(from: [u8; 4], to: [u8; 4], weight: u8) -> [u8; 4] {
    let weight = u32::from(weight);
    let inverse = 255 - weight;
    let channel =
        |a: u8, b: u8| ((u32::from(a) * inverse + u32::from(b) * weight + 127) / 255) as u8;
    [
        channel(from[0], to[0]),
        channel(from[1], to[1]),
        channel(from[2], to[2]),
        channel(from[3], to[3]),
    ]
}

/// Reveal `current` across a moving edge over `anchor`.
pub(crate) fn wipe_frames(
    anchor: &Frame,
    current: &Frame,
    direction: WipeDirection,
    feather: u32,
    passed: u64,
    duration: u64,
) -> Frame {
    let mut output = anchor.clone();
    output.set_pts(current.pts());
    let width = current.width();
    let height = current.height();
    let horizontal = matches!(direction, WipeDirection::Left | WipeDirection::Right);
    let extent = if horizontal { width } else { height };
    let cut = (passed * u64::from(extent) / duration.max(1)) as i64;
    let boundary = match direction {
        WipeDirection::Left | WipeDirection::Up => cut,
        WipeDirection::Right | WipeDirection::Down => i64::from(extent) - cut,
    };
    let low_side_is_current = matches!(direction, WipeDirection::Left | WipeDirection::Up);

    for y in 0..height {
        for x in 0..width {
            let coordinate = if horizontal { x } else { y };
            // Work in half-pixel units so a pixel's centre, not its corner, is
            // compared with the edge.
            let centre = i64::from(coordinate) * 2 + 1;
            let distance = if low_side_is_current {
                boundary * 2 - centre
            } else {
                centre - boundary * 2
            };
            let weight = edge_weight(distance, feather);
            if let (Some(from), Some(to)) = (anchor.pixel(x, y), current.pixel(x, y)) {
                output.set_pixel(x, y, blend_pixel(from, to, weight));
            }
        }
    }
    output
}

/// The current frame's weight at a distance from the edge, in half pixels.
fn edge_weight(distance: i64, feather: u32) -> u8 {
    if feather == 0 {
        return if distance > 0 { 255 } else { 0 };
    }
    let feather = i64::from(feather);
    // `feather` whole pixels is `2 * feather` half pixels; its half width is
    // `feather` half pixels.
    ((distance + feather) * 255 / (2 * feather)).clamp(0, 255) as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    fn context(index: u64) -> FrameContext {
        FrameContext::new(0, 48_000, index)
    }

    fn solid(width: u32, height: u32, value: u8, pts: i64) -> Frame {
        let mut frame = Frame::new(width, height, pts);
        for y in 0..height {
            for x in 0..width {
                frame.set_pixel(x, y, [value, value, value, 255]);
            }
        }
        frame
    }

    fn plan(op: TimelineOp) -> TimelinePlan {
        let mut plan = TimelinePlan::new();
        plan.push(op);
        plan
    }

    #[test]
    fn every_blend_mode_combines_two_pictures_and_keeps_alpha_a_crossfade() {
        let black = solid(1, 1, 0, 0);
        let white = solid(1, 1, 255, 1);
        let half = solid(1, 1, 128, 2);
        let channel = |mode: BlendMode, from: &Frame, to: &Frame, weight: u8| {
            blend_frames_mode(from, to, weight, mode)
                .pixel(0, 0)
                .unwrap()
        };

        // Black over white is the clearest separation of the modes.
        assert_eq!(channel(BlendMode::Multiply, &black, &white, 255)[0], 0);
        assert_eq!(channel(BlendMode::Screen, &black, &white, 255)[0], 255);
        assert_eq!(channel(BlendMode::Overlay, &black, &white, 255)[0], 0);
        assert_eq!(channel(BlendMode::Add, &black, &white, 255)[0], 255);
        assert_eq!(channel(BlendMode::Difference, &black, &white, 255)[0], 255);

        // Mid grey over itself: multiply darkens, screen lightens, difference is
        // zero, add saturates, overlay stays near the base.
        assert!(channel(BlendMode::Multiply, &half, &half, 255)[0] < 128);
        assert!(channel(BlendMode::Screen, &half, &half, 255)[0] > 128);
        assert_eq!(channel(BlendMode::Difference, &half, &half, 255)[0], 0);
        assert_eq!(channel(BlendMode::Add, &half, &half, 255)[0], 255);
        let overlay = channel(BlendMode::Overlay, &half, &half, 255)[0];
        assert!((overlay as i32 - 128).abs() <= 2, "overlay was {overlay}");

        // Zero weight is always the outgoing picture, in every mode.
        for mode in [
            BlendMode::Normal,
            BlendMode::Multiply,
            BlendMode::Screen,
            BlendMode::Overlay,
            BlendMode::Add,
            BlendMode::Difference,
        ] {
            assert_eq!(channel(mode, &half, &white, 0), [128, 128, 128, 255]);
        }
        // Alpha crossfades even in a math mode.
        let mut from = solid(1, 1, 10, 0);
        let mut to = solid(1, 1, 20, 1);
        from.set_pixel(0, 0, [10, 10, 10, 0]);
        to.set_pixel(0, 0, [20, 20, 20, 255]);
        assert_eq!(
            blend_frames_mode(&from, &to, 128, BlendMode::Screen)
                .pixel(0, 0)
                .unwrap()[3],
            128
        );
    }

    #[test]
    fn freeze_holds_the_first_frame_for_n_frames_then_passes() {
        let mut stage = TimelineStage::new(plan(TimelineOp::Freeze { frames: 3 }));
        let first = stage
            .apply(solid(2, 2, 10, 0), &context(0))
            .expect("the first frame");
        assert_eq!(first.pixel(0, 0), Some([10, 10, 10, 255]));
        assert!(stage.apply(solid(2, 2, 20, 1), &context(1)).is_none());
        assert!(stage.apply(solid(2, 2, 30, 2), &context(2)).is_none());
        let passed = stage
            .apply(solid(2, 2, 40, 3), &context(3))
            .expect("the hold is over");
        assert_eq!(passed.pixel(0, 0), Some([40, 40, 40, 255]));
    }

    #[test]
    fn crossfade_reaches_zero_fifty_and_one_hundred_percent() {
        let mut stage = TimelineStage::new(plan(TimelineOp::Crossfade { duration: 2 }));
        let start = stage
            .apply(solid(2, 2, 0, 0), &context(0))
            .expect("the anchor");
        assert_eq!(start.pixel(0, 0), Some([0, 0, 0, 255]));

        let half = stage
            .apply(solid(2, 2, 200, 1), &context(1))
            .expect("the halfway frame");
        assert_eq!((half.width(), half.height()), (2, 2));
        let value = half.pixel(0, 0).expect("a pixel")[0];
        assert!(
            (99..=101).contains(&value),
            "expected about 100, got {value}"
        );

        let done = stage
            .apply(solid(2, 2, 200, 2), &context(2))
            .expect("the completed frame");
        assert_eq!(done.pixel(0, 0), Some([200, 200, 200, 255]));
    }

    #[test]
    fn wipe_direction_selects_which_edge_reveals_first() {
        // Halfway through the transition, with no feather.
        let (width, height) = (8, 8);
        for (direction, low, high) in [
            (WipeDirection::Left, true, false),
            (WipeDirection::Right, false, true),
            (WipeDirection::Up, true, false),
            (WipeDirection::Down, false, true),
        ] {
            let mut stage = TimelineStage::new(plan(TimelineOp::Wipe {
                direction,
                feather: 0,
                duration: 2,
            }));
            stage.apply(solid(width, height, 0, 0), &context(0));
            let frame = stage
                .apply(solid(width, height, 255, 1), &context(1))
                .expect("the wipe frame");
            assert_eq!((frame.width(), frame.height()), (width, height));

            let horizontal = matches!(direction, WipeDirection::Left | WipeDirection::Right);
            let first = frame.pixel(0, 0).expect("a pixel")[0];
            let last = if horizontal {
                frame.pixel(width - 1, 0).expect("a pixel")[0]
            } else {
                frame.pixel(0, height - 1).expect("a pixel")[0]
            };
            let expected_first = if low { 255 } else { 0 };
            let expected_last = if high { 255 } else { 0 };
            assert_eq!(first, expected_first, "{direction:?} first edge");
            assert_eq!(last, expected_last, "{direction:?} last edge");
        }
    }

    #[test]
    fn a_soft_wipe_has_a_gradient_at_the_edge() {
        let mut stage = TimelineStage::new(plan(TimelineOp::Wipe {
            direction: WipeDirection::Left,
            feather: 4,
            duration: 2,
        }));
        stage.apply(solid(8, 1, 0, 0), &context(0));
        let frame = stage
            .apply(solid(8, 1, 255, 1), &context(1))
            .expect("the wipe frame");

        let far = frame.pixel(0, 0).expect("a pixel")[0];
        let edge = frame.pixel(3, 0).expect("a pixel")[0];
        let behind = frame.pixel(6, 0).expect("a pixel")[0];
        assert_eq!(far, 255);
        assert!(edge > 0 && edge < 255, "edge is soft: {edge}");
        assert_eq!(behind, 0);
    }

    #[test]
    fn mismatched_dimensions_fall_back_to_the_current_frame() {
        let mut stage = TimelineStage::new(plan(TimelineOp::Crossfade { duration: 4 }));
        stage.apply(solid(2, 2, 0, 0), &context(0));
        let current = solid(3, 3, 77, 1);
        let output = stage
            .apply(current.clone(), &context(1))
            .expect("the fallback frame");
        assert_eq!(output.width(), 3);
        assert_eq!(output.height(), 3);
        assert_eq!(output, current);
    }

    #[test]
    fn an_empty_stage_is_a_passthrough_and_keeps_dimensions() {
        let mut stage = TimelineStage::new(TimelinePlan::new());
        assert!(stage.is_empty());
        let source = solid(3, 2, 9, 11);
        let output = stage
            .apply(source.clone(), &context(0))
            .expect("passthrough");
        assert_eq!(output, source);
        assert_eq!((output.width(), output.height()), (3, 2));
    }
}
