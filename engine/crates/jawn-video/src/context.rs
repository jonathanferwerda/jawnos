//! The media clock one frame is placed on.
//!
//! Audio is the master and video follows (`docs/video-engine.md` §4.3). The
//! audio engine counts master samples; a [`Frame`](crate::Frame) carries a
//! presentation timestamp in nanoseconds. [`FrameContext`] holds both sides of
//! that conversion at the current rate, plus the frame's index in the chain.
//!
//! The helpers are integer arithmetic and use `u128`/`i128` for the
//! intermediate product, so a long-running master count or a high sample rate
//! cannot overflow. A negative `pts` is legal (preroll or a seek before zero),
//! which is why the sample conversion is signed; [`FrameContext::master_sample`]
//! is an unsigned position, so a negative conversion saturates at zero.

/// Nanoseconds in one second, as the conversion's denominator.
const NANOS_PER_SECOND: u128 = 1_000_000_000;

/// Where one frame sits on the shared media timeline.
///
/// `master_sample` is the audio engine's monotonic sample count, `rate` is that
/// counter's rate (48_000 on the house machines), and `frame_index` is the
/// frame's ordinal in the chain. The three together are enough for a sink to
/// decide whether to present, hold or drop a frame without a second clock.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct FrameContext {
    /// The audio engine's master sample count.
    pub master_sample: u64,
    /// Samples per second in `master_sample` and in the converted `pts`.
    pub rate: u32,
    /// The frame's ordinal, starting at zero.
    pub frame_index: u64,
}

impl FrameContext {
    /// Build a context from an already-known master position.
    pub const fn new(master_sample: u64, rate: u32, frame_index: u64) -> Self {
        Self {
            master_sample,
            rate,
            frame_index,
        }
    }

    /// This context's presentation timestamp in nanoseconds.
    ///
    /// At 48 kHz, 48 samples are exactly 1_000_000 ns, so a millisecond-aligned
    /// clock converts without rounding.
    pub fn pts_ns(&self) -> i64 {
        samples_to_pts_ns(self.master_sample, self.rate)
    }

    /// Build a context from a frame's nanosecond `pts`.
    ///
    /// A negative `pts` legitimately precedes zero on the timeline, but
    /// `master_sample` is unsigned; the conversion saturates at zero. Use
    /// [`pts_ns_to_samples`] when the signed value matters.
    pub fn from_pts_ns(pts_ns: i64, rate: u32, frame_index: u64) -> Self {
        let samples = pts_ns_to_samples(pts_ns, rate);
        Self {
            master_sample: samples.max(0) as u64,
            rate,
            frame_index,
        }
    }
}

/// Convert a master sample count to nanoseconds at `rate`.
///
/// A zero rate has no timeline, so it maps to zero rather than dividing by
/// zero. The result saturates at [`i64::MAX`].
pub fn samples_to_pts_ns(samples: u64, rate: u32) -> i64 {
    if rate == 0 {
        return 0;
    }
    let ns = u128::from(samples) * NANOS_PER_SECOND / u128::from(rate);
    i64::try_from(ns).unwrap_or(i64::MAX)
}

/// Convert a nanosecond `pts` to a signed sample count at `rate`.
///
/// Signed because a preroll frame may sit before zero. The result saturates at
/// the `i64` bounds; a zero rate maps to zero.
pub fn pts_ns_to_samples(pts_ns: i64, rate: u32) -> i64 {
    if rate == 0 {
        return 0;
    }
    let samples = i128::from(pts_ns) * i128::from(rate) / NANOS_PER_SECOND as i128;
    if samples > i128::from(i64::MAX) {
        i64::MAX
    } else if samples < i128::from(i64::MIN) {
        i64::MIN
    } else {
        samples as i64
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_millisecond_is_forty_eight_samples() {
        assert_eq!(samples_to_pts_ns(0, 48_000), 0);
        assert_eq!(samples_to_pts_ns(48, 48_000), 1_000_000);
        assert_eq!(samples_to_pts_ns(48_000, 48_000), 1_000_000_000);
    }

    #[test]
    fn a_context_maps_its_master_sample_to_pts() {
        let ctx = FrameContext::new(48_000, 48_000, 30);
        assert_eq!(ctx.pts_ns(), 1_000_000_000);
        assert_eq!(ctx.frame_index, 30);
    }

    #[test]
    fn a_pts_round_trips_at_a_millisecond_boundary() {
        let ctx = FrameContext::from_pts_ns(1_000_000, 48_000, 12);
        assert_eq!(ctx.master_sample, 48);
        assert_eq!(ctx.rate, 48_000);
        assert_eq!(ctx.frame_index, 12);
        assert_eq!(ctx.pts_ns(), 1_000_000);
    }

    #[test]
    fn a_negative_pts_is_signed_but_the_context_saturates_at_zero() {
        assert_eq!(pts_ns_to_samples(-1_000_000_000, 48_000), -48_000);
        let ctx = FrameContext::from_pts_ns(-1_000_000, 48_000, 0);
        assert_eq!(ctx.master_sample, 0);
    }

    #[test]
    fn a_zero_rate_has_no_timeline() {
        assert_eq!(samples_to_pts_ns(48, 0), 0);
        assert_eq!(pts_ns_to_samples(1_000_000, 0), 0);
    }

    #[test]
    fn a_long_master_count_does_not_overflow_the_intermediate() {
        // Roughly 12 years at 48 kHz: the product still fits in u128.
        let pts = samples_to_pts_ns(u64::MAX, 48_000);
        assert_eq!(pts, i64::MAX);
    }
}
