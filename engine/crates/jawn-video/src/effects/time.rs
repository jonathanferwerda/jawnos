//! Temporal pedals: frame trails from a bounded ring buffer. The effect
//! preserves the current frame's `pts`, so it never moves the picture against
//! the audio clock.

use std::sync::Mutex;

use crate::{Effect, Frame, BYTES_PER_PIXEL};

/// The history ceiling: at most this many bytes of past frames are retained.
const MAX_HISTORY_BYTES: usize = 32 * 1024 * 1024;

/// Blend the current frame with faded copies of the frames just before it.
///
/// `count` is the number of frames kept in history (`1..=16`), `decay` is the
/// percentage weight each older frame keeps (`0..=100`) and `mix` is how far the
/// whole blend is lerped away from the current frame (`0..=100`). All controls
/// are clamped when the effect is built. History is cleared when the frame size
/// changes or `pts` moves backward (a seek), and the first frame after any reset
/// is returned unchanged. The history is capped by both `count` and a 32 MiB
/// byte budget. The current frame's `pts` and alpha are always preserved.
#[derive(Debug)]
pub struct Trails {
    count: u8,
    decay: u8,
    mix: u8,
    state: Mutex<TrailState>,
}

#[derive(Debug, Default)]
struct TrailState {
    seen: bool,
    width: u32,
    height: u32,
    last_pts: i64,
    frames: Vec<Frame>,
    bytes: usize,
}

impl TrailState {
    fn clear(&mut self) {
        self.frames.clear();
        self.bytes = 0;
    }

    /// Append a frame, then drop the oldest until both the count and the byte
    /// budget hold. A frame larger than the whole budget drops itself, leaving
    /// the history harmless and empty.
    fn push(&mut self, frame: Frame, count: usize) {
        self.bytes = self.bytes.saturating_add(frame.data().len());
        self.frames.push(frame);
        while self.frames.len() > count {
            let dropped = self.frames.remove(0);
            self.bytes = self.bytes.saturating_sub(dropped.data().len());
        }
        while self.bytes > MAX_HISTORY_BYTES && !self.frames.is_empty() {
            let dropped = self.frames.remove(0);
            self.bytes = self.bytes.saturating_sub(dropped.data().len());
        }
    }
}

impl Trails {
    /// Build the effect, clamping each control to its meaningful range.
    pub fn new(count: u8, decay: u8, mix: u8) -> Self {
        Self {
            count: count.clamp(1, 16),
            decay: decay.min(100),
            mix: mix.min(100),
            state: Mutex::new(TrailState::default()),
        }
    }

    #[cfg(test)]
    fn history_bytes(&self) -> usize {
        self.state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner())
            .bytes
    }
}

impl Effect for Trails {
    fn name(&self) -> &'static str {
        "trails"
    }

    fn apply(&self, frame: &mut Frame) {
        let width = frame.width();
        let height = frame.height();
        let pts = frame.pts();
        let mut state = self
            .state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());

        let size_changed = state.seen && (state.width != width || state.height != height);
        // A seek (or any backward jump) restarts the history; an equal `pts`
        // is a repeated frame, which may still accumulate.
        let time_reversed = state.seen && pts < state.last_pts;
        if size_changed || time_reversed {
            state.clear();
        }
        state.seen = true;
        state.width = width;
        state.height = height;
        state.last_pts = pts;

        // Keep the frame as it arrived, before any blending touches it.
        state.push(frame.clone(), usize::from(self.count));

        // A reset leaves only the current frame; nothing older to blend with.
        if state.frames.len() < 2 {
            return;
        }

        let decay = f32::from(self.decay) / 100.0;
        let mix = f32::from(self.mix) / 100.0;
        let len = state.frames.len();
        let mut weights = Vec::with_capacity(len);
        let mut total = 0.0f32;
        let mut weight = 1.0f32;
        for _ in 0..len {
            weights.push(weight);
            total += weight;
            weight *= decay;
        }

        for y in 0..height {
            for x in 0..width {
                let current = frame.pixel(x, y).unwrap_or([0, 0, 0, 0]);
                let mut accum = [0.0f32; 3];
                for (k, past) in state.frames.iter().rev().enumerate() {
                    let weight = weights[k];
                    if weight == 0.0 {
                        continue;
                    }
                    let row = past.row(y);
                    let offset = x as usize * BYTES_PER_PIXEL;
                    accum[0] += row[offset] as f32 * weight;
                    accum[1] += row[offset + 1] as f32 * weight;
                    accum[2] += row[offset + 2] as f32 * weight;
                }
                let mut out = [0u8; BYTES_PER_PIXEL];
                for channel in 0..3 {
                    let blended = accum[channel] / total;
                    let value = f32::from(current[channel]) * (1.0 - mix) + blended * mix;
                    out[channel] = value.clamp(0.0, 255.0).round() as u8;
                }
                out[3] = current[3];
                frame.set_pixel(x, y, out);
            }
        }

        // The blend must never re-time the picture against the audio clock.
        frame.set_pts(pts);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn solid(width: u32, height: u32, pts: i64, rgba: [u8; 4]) -> Frame {
        let mut frame = Frame::new(width, height, pts);
        for y in 0..height {
            for x in 0..width {
                frame.set_pixel(x, y, rgba);
            }
        }
        frame
    }

    #[test]
    fn trails_preserves_dimensions_stride_and_pts() {
        let trails = Trails::new(8, 50, 50);
        let mut frame = solid(7, 5, 77, [10, 20, 30, 220]);
        let before = (frame.width(), frame.height(), frame.stride(), frame.pts());
        trails.apply(&mut frame);
        let after = (frame.width(), frame.height(), frame.stride(), frame.pts());
        assert_eq!(before, after);
    }

    #[test]
    fn the_first_frame_after_a_reset_is_unchanged() {
        let trails = Trails::new(4, 80, 100);
        let mut frame = solid(6, 4, 10, [200, 120, 60, 255]);
        let expected = frame.clone();
        trails.apply(&mut frame);
        assert_eq!(frame, expected);
    }

    #[test]
    fn a_second_frame_shows_the_previous_frame_where_the_trail_is_bright() {
        let trails = Trails::new(4, 80, 100);
        let mut first = solid(6, 4, 10, [255, 255, 255, 255]);
        trails.apply(&mut first);
        let mut second = solid(6, 4, 20, [0, 0, 0, 255]);
        trails.apply(&mut second);
        let pixel = second.pixel(0, 0).unwrap();
        assert!(pixel[0] > 0, "expected a visible trail, got {pixel:?}");
        assert_eq!(pixel[3], 255);
        assert_eq!(second.pts(), 20);
    }

    #[test]
    fn a_backward_pts_resets_the_history() {
        let trails = Trails::new(4, 80, 100);
        let mut bright = solid(6, 4, 100, [255, 255, 255, 255]);
        trails.apply(&mut bright);
        let mut rewound = solid(6, 4, 50, [0, 0, 0, 255]);
        let expected = rewound.clone();
        trails.apply(&mut rewound);
        assert_eq!(rewound, expected);
    }

    #[test]
    fn a_huge_history_stays_within_the_byte_budget() {
        let trails = Trails::new(200, 50, 50);
        assert_eq!(trails.count, 16);
        {
            let mut state = trails
                .state
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            for _ in 0..10 {
                state.push(Frame::new(1024, 1024, 0), usize::from(trails.count));
            }
            assert!(state.frames.len() <= 16);
            assert!(state.bytes <= MAX_HISTORY_BYTES);
        }
        assert!(trails.history_bytes() <= MAX_HISTORY_BYTES);
    }

    #[test]
    fn trails_clamps_its_controls_when_built() {
        let trails = Trails::new(0, 200, 150);
        assert_eq!((trails.count, trails.decay, trails.mix), (1, 100, 100));
    }

    #[test]
    fn trails_is_send() {
        fn assert_send<T: Send>() {}
        assert_send::<Trails>();
    }
}
