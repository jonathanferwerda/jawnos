//! The extended video effect catalogue.
//!
//! The first slice in `lib.rs` carries the simple colour and geometry
//! primitives. This module adds the larger families the pedalboard offers:
//! colour grading and looks, optics and glow, stylisation, spatial compositing
//! and temporal trails.
//!
//! Every effect here obeys the same contract as the ones in `lib.rs`: it changes
//! pixels only, never the frame's width, height, stride, format or `pts`. That
//! invariant is what keeps picture and sound lined up no matter which pedals a
//! person switches on: the engine paces frames by the audio master clock
//! (`FrameContext::master_sample`) and the clock decision compares the frame's
//! own `pts`, so an effect that preserved `pts` cannot shift the picture
//! against the sound. See `docs/video-engine.md` §5.3 and the sync test in
//! `plan.rs`.

pub mod color;
pub mod optics;
pub mod spatial;
pub mod style;
pub mod time;

pub use color::{Duotone, LiftGammaGain, Lut3d, LutError};
pub use optics::{
    Bloom, ChromaticAberration, GaussianBlur, KawaseBlur, LensDistortion, MotionBlur, ZoomBlur,
};
pub use spatial::{Perspective, ShapeMask, Transform2d};
pub use style::{Crt, FilmGrain, Glitch, Halftone, Pixelate, Unsharp};
pub use time::Trails;
