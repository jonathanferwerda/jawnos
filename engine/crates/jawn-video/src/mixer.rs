//! The multi-source program mixer: one program, one queued switch.
//!
//! The frame graph used to own exactly one [`Source`]. A Studio switch needs
//! two: the program that is on air and the target the operator chose next. This
//! module keeps that state in one place so `serve.rs`'s worker can pull a single
//! combined frame each iteration.
//!
//! **The program timeline.** A switch must not reset the output `pts`: the
//! audio clock compares a frame's target sample against the master, so a reset
//! would make the worker hold or drop every frame until the master caught up
//! again. Each [`ProgramSource`] therefore carries an offset added to the
//! source's own `pts`; the first source starts at zero, so an ordinary run is
//! byte-for-byte what it was. A cut re-anchors the incoming source one frame
//! after the last presented program frame. A fade or wipe anchors the target to
//! the first blended frame, so the outgoing source's cadence carries the
//! transition and the target simply continues it.
//!
//! **Timeline reset.** The one-shot [`TimelineStage`](crate::TimelineStage)
//! belongs to one program: its freeze/crossfade/wipe anchor is the first frame
//! of a run. [`MixerFrame::program_changed`] tells the worker to rebuild the
//! stage when a cut lands or a transition finishes, so a new program starts its
//! own timeline while effects, geometry and sinks keep running.
//!
//! Blending reuses the timeline's integer helpers ([`blend_frames`],
//! [`wipe_frames`]) so a fade in the switcher and a crossfade in the plan have
//! the same pixels. Everything here is dependency-free.

use crate::source::{FrameRate, Source, SourceInfo};
use crate::timeline::{blend_frames, blend_frames_mode, wipe_frames};
use crate::{BlendMode, Frame, WipeDirection};

/// The three ways a switch can change the program.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum TransitionKind {
    /// Replace the program at the next frame.
    Cut,
    /// Blend the two sources over a fixed number of frames.
    Fade,
    /// Combine the two sources with a standard math blend mode.
    Blend,
    /// Reveal the target across a moving edge.
    Wipe,
}

impl TransitionKind {
    /// Parse the switch's `kind` string.
    pub(crate) fn from_wire(name: &str) -> Option<Self> {
        match name {
            "cut" => Some(TransitionKind::Cut),
            "fade" => Some(TransitionKind::Fade),
            "blend" => Some(TransitionKind::Blend),
            "wipe" => Some(TransitionKind::Wipe),
            _ => None,
        }
    }

    /// The wire name a reply or status line writes.
    pub(crate) const fn as_str(self) -> &'static str {
        match self {
            TransitionKind::Cut => "cut",
            TransitionKind::Fade => "fade",
            TransitionKind::Blend => "blend",
            TransitionKind::Wipe => "wipe",
        }
    }
}

/// A resolved transition: the duration is already in frames.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Transition {
    /// Which transition to run.
    pub(crate) kind: TransitionKind,
    /// Blended output frames; zero only for a cut.
    pub(crate) frames: u64,
    /// Which edge a wipe reveals from.
    pub(crate) direction: WipeDirection,
    /// Wipe edge softness in pixels; zero is a hard edge.
    pub(crate) feather: u32,
    /// Which mode a `Blend` transition uses; ignored by cut, fade and wipe.
    pub(crate) mode: BlendMode,
}

impl Transition {
    /// Build a transition from its resolved parts.
    pub(crate) fn new(
        kind: TransitionKind,
        frames: u64,
        direction: WipeDirection,
        feather: u32,
    ) -> Self {
        Self {
            kind,
            frames,
            direction,
            feather,
            mode: BlendMode::Normal,
        }
    }

    /// Choose the math mode a `Blend` transition uses, builder style.
    pub(crate) fn with_mode(mut self, mode: BlendMode) -> Self {
        self.mode = mode;
        self
    }

    /// The immediate transition.
    pub(crate) fn cut() -> Self {
        Self::new(TransitionKind::Cut, 0, WipeDirection::Left, 0)
    }

    /// Blend `progress` of the way from `from` to `to` over `total` frames.
    ///
    /// `progress` runs `1..=total`, so the last blended frame already *is* the
    /// target; the caller can then make the target the program without a jump.
    fn blend(&self, from: &Frame, to: &Frame, progress: u64, total: u64) -> Frame {
        let total = total.max(1);
        let progress = progress.clamp(1, total);
        match self.kind {
            TransitionKind::Cut => to.clone(),
            TransitionKind::Fade => {
                let weight = (u128::from(progress) * 255 / u128::from(total)) as u8;
                blend_frames(from, to, weight)
            }
            TransitionKind::Blend => {
                let weight = (u128::from(progress) * 255 / u128::from(total)) as u8;
                blend_frames_mode(from, to, weight, self.mode)
            }
            TransitionKind::Wipe => {
                wipe_frames(from, to, self.direction, self.feather, progress, total)
            }
        }
    }
}

/// One frame of program output, after any transition blend.
pub(crate) struct MixerFrame {
    /// The frame to hand to geometry, effects, timeline and the sinks.
    pub(crate) frame: Frame,
    /// True when this frame is the first of a new program.
    pub(crate) program_changed: bool,
}

/// One source in the graph, with the offset that keeps its `pts` on the
/// program timeline.
struct ProgramSource {
    /// The decoder or pattern.
    source: Box<dyn Source>,
    /// The name the status line reports.
    name: String,
    /// The shape the source declared when it was built.
    info: SourceInfo,
    /// Nanoseconds added to the source's own `pts`.
    offset: i64,
    /// True until the first frame anchors this source to the program.
    reanchor: bool,
}

/// A fade or wipe in flight.
struct ActiveTransition {
    /// The incoming source.
    target: ProgramSource,
    /// The resolved transition.
    transition: Transition,
    /// The offset that puts the target on the program timeline.
    target_offset: Option<i64>,
    /// Blended frames produced so far.
    passed: u64,
}

/// The program and any switch that is taking effect.
pub(crate) struct ProgramMixer {
    /// What is on air.
    program: ProgramSource,
    /// A cut waiting for the next frame.
    pending_cut: Option<ProgramSource>,
    /// A fade or wipe in flight.
    transition: Option<ActiveTransition>,
    /// The last program `pts` produced, so a cut continues from it.
    cursor: Option<i64>,
    /// A program queued to start when the current one ends. Unlike a cut it is
    /// not applied on the next frame: an episode list hands the next film over
    /// at the natural end, so the output timeline never breaks.
    next_program: Option<ProgramSource>,
}

impl ProgramMixer {
    /// Wrap one source as the program.
    pub(crate) fn new(source: Box<dyn Source>) -> Self {
        let name = source.name().to_string();
        Self::with_name(source, name)
    }

    /// Wrap one source as the program under a caller's label.
    pub(crate) fn with_name(source: Box<dyn Source>, name: String) -> Self {
        let info = source.describe();
        Self {
            program: ProgramSource {
                source,
                name,
                info,
                offset: 0,
                reanchor: false,
            },
            pending_cut: None,
            transition: None,
            cursor: None,
            next_program: None,
        }
    }

    /// The program's wire name.
    pub(crate) fn program_name(&self) -> &str {
        &self.program.name
    }

    /// The program's declared shape.
    pub(crate) fn program_info(&self) -> SourceInfo {
        self.program.info
    }

    /// The last program `pts` produced, or `None` before the first frame.
    ///
    /// The worker uses it to resume a rebuilt decoder at the position the
    /// program had reached.
    pub(crate) fn last_program_pts(&self) -> Option<i64> {
        self.cursor
    }

    /// The running transition and how many frames it has left, if any.
    pub(crate) fn transition_status(&self) -> Option<(TransitionKind, BlendMode, u64)> {
        self.transition.as_ref().map(|active| {
            (
                active.transition.kind,
                active.transition.mode,
                active.transition.frames.saturating_sub(active.passed),
            )
        })
    }

    /// Queue a hard cut for the next frame, superseding any transition.
    pub(crate) fn queue_cut(&mut self, target: Box<dyn Source>, name: String) {
        let info = target.describe();
        self.transition = None;
        self.next_program = None;
        self.pending_cut = Some(ProgramSource {
            source: target,
            name,
            info,
            offset: 0,
            reanchor: true,
        });
    }

    /// Start a fade or wipe, superseding any queued cut or transition.
    pub(crate) fn begin_transition(
        &mut self,
        target: Box<dyn Source>,
        name: String,
        transition: Transition,
    ) {
        let info = target.describe();
        self.pending_cut = None;
        self.next_program = None;
        self.transition = Some(ActiveTransition {
            target: ProgramSource {
                source: target,
                name,
                info,
                offset: 0,
                reanchor: false,
            },
            transition,
            target_offset: None,
            passed: 0,
        });
    }

    /// Queue a program to start when the current one ends.
    ///
    /// The queued source is held without taking over; when the program's own
    /// `next_frame` returns `None`, the queued source becomes the program and
    /// continues the timeline one frame after the last presented frame. A
    /// manual cut, a transition or a seek supersedes it.
    pub(crate) fn queue_next(&mut self, target: Box<dyn Source>, name: String) {
        let info = target.describe();
        self.next_program = Some(ProgramSource {
            source: target,
            name,
            info,
            offset: 0,
            reanchor: true,
        });
    }

    /// Re-anchor the program at `pts_ns`, dropping any queued cut or running
    /// transition.
    ///
    /// A backward seek in the master clock lands here: the source is moved to
    /// the new position and the program `pts` maps straight through again
    /// (`offset = 0`, `reanchor = false`), so the next frame carries the
    /// source's own `pts` rather than continuing from the old cursor. The
    /// switch in flight belongs to the old position, so it is discarded.
    pub(crate) fn seek_to(&mut self, pts_ns: i64) -> Result<(), crate::SourceError> {
        // Move the program first: a source that cannot seek leaves the queued
        // switch and the running transition exactly as they were.
        self.program.source.seek_to(pts_ns)?;
        self.pending_cut = None;
        self.transition = None;
        self.next_program = None;
        self.program.offset = 0;
        self.program.reanchor = false;
        self.cursor = None;
        Ok(())
    }

    /// Pull the next program frame, applying a queued cut or running a
    /// transition. `Ok(None)` means the program ended.
    pub(crate) fn next_frame(&mut self) -> Result<Option<MixerFrame>, crate::SourceError> {
        let mut changed = false;
        if let Some(mut target) = self.pending_cut.take() {
            target.reanchor = true;
            self.program = target;
            self.transition = None;
            changed = true;
        }

        if self.transition.is_some() {
            return self.next_transition_frame();
        }

        let Some(mut frame) = self.program.source.next_frame()? else {
            // The program ended. A queued next program takes over on the same
            // timeline one frame later, so an episode change never breaks the
            // output; with none queued, the program is over.
            let Some(mut next) = self.next_program.take() else {
                return Ok(None);
            };
            next.reanchor = true;
            self.program = next;
            let Some(mut frame) = self.program.source.next_frame()? else {
                return Ok(None);
            };
            let pts = self.map_program_pts(frame.pts());
            frame.set_pts(pts);
            self.cursor = Some(pts);
            return Ok(Some(MixerFrame {
                frame,
                program_changed: true,
            }));
        };
        let pts = self.map_program_pts(frame.pts());
        frame.set_pts(pts);
        self.cursor = Some(pts);
        Ok(Some(MixerFrame {
            frame,
            program_changed: changed,
        }))
    }

    /// Add the program offset, anchoring the source on its first frame.
    fn map_program_pts(&mut self, pts: i64) -> i64 {
        if self.program.reanchor {
            self.program.reanchor = false;
            self.program.offset = match self.cursor {
                Some(cursor) => cursor
                    .saturating_add(step_ns(&self.program.info.fps))
                    .saturating_sub(pts),
                None => 0,
            };
        }
        pts.saturating_add(self.program.offset)
    }

    /// Pull from both sides and blend the next frame.
    fn next_transition_frame(&mut self) -> Result<Option<MixerFrame>, crate::SourceError> {
        let current = self.program.source.next_frame()?;
        let target = {
            let active = match self.transition.as_mut() {
                Some(active) => active,
                None => return Ok(None),
            };
            active.target.source.next_frame()?
        };

        match (current, target) {
            (Some(current), Some(target)) => {
                let mut current = current;
                let current_pts = self.map_program_pts(current.pts());
                current.set_pts(current_pts);

                let active = match self.transition.as_mut() {
                    Some(active) => active,
                    None => return Ok(None),
                };
                if active.target_offset.is_none() {
                    active.target_offset = Some(current_pts.saturating_sub(target.pts()));
                }
                let offset = active.target_offset.unwrap_or(0);
                let mut target = target;
                target.set_pts(target.pts().saturating_add(offset));

                let total = active.transition.frames.max(1);
                let progress = active.passed.saturating_add(1).min(total);
                let mut output = active.transition.blend(&current, &target, progress, total);
                output.set_pts(current_pts);
                active.passed = active.passed.saturating_add(1);
                let done = active.passed >= total;

                self.cursor = Some(current_pts);
                if done {
                    let Some(active) = self.transition.take() else {
                        return Ok(None);
                    };
                    let mut program = active.target;
                    program.offset = active.target_offset.unwrap_or(0);
                    program.reanchor = false;
                    self.program = program;
                    return Ok(Some(MixerFrame {
                        frame: output,
                        program_changed: true,
                    }));
                }
                Ok(Some(MixerFrame {
                    frame: output,
                    program_changed: false,
                }))
            }
            (None, Some(target)) => {
                // The outgoing program ended: finish the switch to the target
                // and let it continue on the program timeline.
                let mut target = target;
                let (program, step) = match self.transition.take() {
                    Some(active) => {
                        let step = step_ns(&active.target.info.fps);
                        (active.target, step)
                    }
                    None => return Ok(None),
                };
                let pts = match self.cursor {
                    Some(cursor) => cursor.saturating_add(step),
                    None => target.pts(),
                };
                let mut program = program;
                program.offset = pts.saturating_sub(target.pts());
                program.reanchor = false;
                target.set_pts(pts);
                self.program = program;
                self.cursor = Some(pts);
                Ok(Some(MixerFrame {
                    frame: target,
                    program_changed: true,
                }))
            }
            (Some(current), None) => {
                // The incoming source ended before the blend did: keep the
                // program that is already on air rather than cutting to nothing.
                self.transition = None;
                let mut current = current;
                let pts = self.map_program_pts(current.pts());
                current.set_pts(pts);
                self.cursor = Some(pts);
                Ok(Some(MixerFrame {
                    frame: current,
                    program_changed: false,
                }))
            }
            (None, None) => {
                self.transition = None;
                Ok(None)
            }
        }
    }
}

/// The nanoseconds one frame occupies at `fps`, at least one.
fn step_ns(fps: &FrameRate) -> i64 {
    fps.frame_duration_ns(1).max(1)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::source::{FrameRate, TestPatternSource};

    const RED: [u8; 4] = [255, 0, 0, 255];
    const BLUE: [u8; 4] = [0, 0, 255, 255];

    fn solid(colour: [u8; 4]) -> Box<dyn Source> {
        Box::new(TestPatternSource::solid(
            4,
            1,
            FrameRate::hz(10),
            None,
            colour,
        ))
    }

    fn red_mixer() -> ProgramMixer {
        ProgramMixer::with_name(solid(RED), "red".to_string())
    }

    #[test]
    fn a_cut_changes_the_program_and_continues_the_pts() {
        let mut mixer = red_mixer();
        let first = mixer.next_frame().expect("no error").expect("a frame");
        assert_eq!(first.frame.pixel(0, 0), Some(RED));
        assert_eq!(first.frame.pts(), 0);

        mixer.queue_cut(solid(BLUE), "blue".to_string());
        let switched = mixer.next_frame().expect("no error").expect("a frame");
        assert!(switched.program_changed, "the cut starts a new program");
        assert_eq!(switched.frame.pixel(0, 0), Some(BLUE));
        assert_eq!(mixer.program_name(), "blue");
        // 10 fps is 100 ms a frame: the program continues, it does not reset.
        assert_eq!(switched.frame.pts(), 100_000_000);
    }

    #[test]
    fn a_queued_next_program_continues_after_the_program_ends() {
        let a = Box::new(TestPatternSource::solid(
            4,
            1,
            FrameRate::hz(10),
            Some(2),
            RED,
        ));
        let mut mixer = ProgramMixer::with_name(a, "a".to_string());
        let first = mixer.next_frame().expect("no error").expect("a frame");
        assert_eq!(first.frame.pixel(0, 0), Some(RED));
        assert_eq!(first.frame.pts(), 0);
        let second = mixer.next_frame().expect("no error").expect("a frame");
        assert_eq!(second.frame.pts(), 100_000_000);

        // Queue the next program while A still plays; it must not take over.
        mixer.queue_next(solid(BLUE), "b".to_string());
        assert_eq!(mixer.program_name(), "a");

        // A has no more frames: the queued B starts one frame later.
        let next = mixer.next_frame().expect("no error").expect("a frame");
        assert!(next.program_changed, "the queued program begins");
        assert_eq!(next.frame.pixel(0, 0), Some(BLUE));
        assert_eq!(mixer.program_name(), "b");
        assert_eq!(next.frame.pts(), 200_000_000);
    }

    #[test]
    fn a_fade_blends_midway_and_lands_on_the_target() {
        let mut mixer = red_mixer();
        mixer.next_frame().expect("no error").expect("a frame");
        mixer.begin_transition(
            solid(BLUE),
            "blue".to_string(),
            Transition::new(TransitionKind::Fade, 4, WipeDirection::Left, 0),
        );

        let mut frames = Vec::new();
        for _ in 0..4 {
            frames.push(mixer.next_frame().expect("no error").expect("a frame"));
        }

        // The midpoint is a blend of both colours, not either solid one.
        let midpoint = frames[1].frame.pixel(0, 0).expect("a pixel");
        assert!(midpoint[0] > 0 && midpoint[2] > 0, "midpoint: {midpoint:?}");
        assert_ne!(midpoint, RED);
        assert_ne!(midpoint, BLUE);

        // The duration is respected: four blended frames, the last fully blue.
        assert_eq!(frames[3].frame.pixel(0, 0), Some(BLUE));
        assert!(frames[3].program_changed);
        assert_eq!(mixer.program_name(), "blue");
        assert_eq!(mixer.transition_status(), None);

        // The program pts keeps advancing through the blend.
        assert_eq!(frames[0].frame.pts(), 100_000_000);
        assert_eq!(frames[3].frame.pts(), 400_000_000);
    }

    fn first_wipe_frame(direction: WipeDirection, feather: u32) -> Frame {
        let mut mixer = red_mixer();
        mixer.next_frame().expect("no error").expect("a frame");
        mixer.begin_transition(
            solid(BLUE),
            "blue".to_string(),
            Transition::new(TransitionKind::Wipe, 4, direction, feather),
        );
        mixer
            .next_frame()
            .expect("no error")
            .expect("a frame")
            .frame
    }

    #[test]
    fn a_wipe_direction_selects_which_edge_reveals_first() {
        let left = first_wipe_frame(WipeDirection::Left, 0);
        assert_eq!(left.pixel(0, 0), Some(BLUE), "left edge reveals first");
        assert_eq!(left.pixel(3, 0), Some(RED), "right edge is still old");

        let right = first_wipe_frame(WipeDirection::Right, 0);
        assert_eq!(right.pixel(3, 0), Some(BLUE), "right edge reveals first");
        assert_eq!(right.pixel(0, 0), Some(RED), "left edge is still old");
    }

    #[test]
    fn a_soft_wipe_has_a_gradient_at_the_edge() {
        let hard = first_wipe_frame(WipeDirection::Left, 0);
        assert_eq!(
            hard.pixel(1, 0),
            Some(RED),
            "a hard edge is one or the other"
        );

        let soft = first_wipe_frame(WipeDirection::Left, 2);
        let edge = soft.pixel(1, 0).expect("a pixel");
        assert!(
            edge[0] > 0 && edge[2] > 0,
            "feather blends the edge: {edge:?}"
        );
    }

    #[test]
    fn a_short_target_keeps_the_program_on_air() {
        // The incoming source is one frame; the outgoing one is endless, so the
        // switch is abandoned and the old program keeps running.
        let mut mixer = red_mixer();
        mixer.next_frame().expect("no error").expect("a frame");
        let target = Box::new(TestPatternSource::solid(
            4,
            1,
            FrameRate::hz(10),
            Some(1),
            BLUE,
        ));
        mixer.begin_transition(
            target,
            "blue".to_string(),
            Transition::new(TransitionKind::Fade, 8, WipeDirection::Left, 0),
        );
        // First frame is the blend of red and the only blue frame.
        mixer.next_frame().expect("no error").expect("a frame");
        // Second frame: target is exhausted, the program stays red.
        let held = mixer.next_frame().expect("no error").expect("a frame");
        assert_eq!(held.frame.pixel(0, 0), Some(RED));
        assert!(!held.program_changed);
        assert_eq!(mixer.program_name(), "red");
        assert_eq!(mixer.transition_status(), None);
    }

    #[test]
    fn an_ending_program_still_finishes_the_transition() {
        // The outgoing source ends during the blend, so the target takes over.
        let mut mixer = ProgramMixer::with_name(
            Box::new(TestPatternSource::solid(
                4,
                1,
                FrameRate::hz(10),
                Some(1),
                RED,
            )),
            "red".to_string(),
        );
        mixer.next_frame().expect("no error").expect("a frame");
        mixer.begin_transition(
            solid(BLUE),
            "blue".to_string(),
            Transition::new(TransitionKind::Fade, 8, WipeDirection::Left, 0),
        );
        // The outgoing source is exhausted; the target becomes the program.
        let frame = mixer.next_frame().expect("no error").expect("a frame");
        assert!(frame.program_changed);
        assert_eq!(frame.frame.pixel(0, 0), Some(BLUE));
        assert_eq!(mixer.program_name(), "blue");
    }

    #[test]
    fn a_seek_moves_the_program_to_the_target_pts_and_drops_a_pending_cut() {
        let mut mixer = red_mixer();
        mixer.next_frame().expect("no error").expect("a frame");
        mixer.queue_cut(solid(BLUE), "blue".to_string());

        mixer
            .seek_to(1_000_000_000)
            .expect("the pattern source can seek");

        let frame = mixer.next_frame().expect("no error").expect("a frame");
        // The queued cut never fired: the program is still red, and the next
        // frame carries the seek target as its pts.
        assert_eq!(mixer.program_name(), "red");
        assert!(!frame.program_changed);
        assert_eq!(frame.frame.pixel(0, 0), Some(RED));
        assert_eq!(frame.frame.pts(), 1_000_000_000);
        assert_eq!(mixer.last_program_pts(), Some(1_000_000_000));
    }

    #[test]
    fn a_seek_drops_a_running_transition() {
        let mut mixer = red_mixer();
        mixer.next_frame().expect("no error").expect("a frame");
        mixer.begin_transition(
            solid(BLUE),
            "blue".to_string(),
            Transition::new(TransitionKind::Fade, 4, WipeDirection::Left, 0),
        );
        assert!(mixer.transition_status().is_some());

        mixer
            .seek_to(2_000_000_000)
            .expect("the pattern source can seek");

        assert_eq!(mixer.transition_status(), None);
        let frame = mixer.next_frame().expect("no error").expect("a frame");
        assert_eq!(frame.frame.pts(), 2_000_000_000);
        assert_eq!(frame.frame.pixel(0, 0), Some(RED));
    }
}
