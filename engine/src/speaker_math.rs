//! The pure arithmetic of a speaker match.
//!
//! A speaker profile is a vector from an embedding model. Comparing a turn to
//! a profile is a cosine similarity in `[-1, 1]`; the number a person reads is
//! that score, clamped to `[0, 1]`. None of this needs the C library or an
//! audio device, so the default suite tests it (docs/voice-speaker.md).

/// Cosine similarity, or `None` when the vectors are empty, differ in length,
/// or one of them is all zeroes (a model that returned nothing).
pub fn cosine(a: &[f32], b: &[f32]) -> Option<f32> {
    if a.is_empty() || a.len() != b.len() {
        return None;
    }
    let mut dot = 0.0f64;
    let mut norm_a = 0.0f64;
    let mut norm_b = 0.0f64;
    for (x, y) in a.iter().zip(b.iter()) {
        let x = f64::from(*x);
        let y = f64::from(*y);
        dot += x * y;
        norm_a += x * x;
        norm_b += y * y;
    }
    if norm_a <= 0.0 || norm_b <= 0.0 {
        return None;
    }
    Some((dot / (norm_a.sqrt() * norm_b.sqrt())) as f32)
}

/// The score shown to a person. The model's cosine is not a calibrated
/// posterior, so this is a clamp, not a fit: the docs and the prompt call it a
/// similarity, never a certainty.
pub fn probability(score: f32) -> f32 {
    if score.is_nan() {
        return 0.0;
    }
    score.clamp(0.0, 1.0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn identical_vectors_are_one() {
        let score = cosine(&[1.0, 2.0, 3.0], &[1.0, 2.0, 3.0]).unwrap();
        assert!((score - 1.0).abs() < 1e-6);
    }

    #[test]
    fn opposite_vectors_are_minus_one() {
        let score = cosine(&[1.0, 0.0], &[-1.0, 0.0]).unwrap();
        assert!((score + 1.0).abs() < 1e-6);
    }

    #[test]
    fn orthogonal_vectors_are_zero() {
        let score = cosine(&[1.0, 0.0], &[0.0, 1.0]).unwrap();
        assert!(score.abs() < 1e-6);
    }

    #[test]
    fn scale_does_not_change_the_score() {
        let a = cosine(&[1.0, 2.0, 3.0], &[1.0, 2.0, 3.0]).unwrap();
        let b = cosine(&[10.0, 20.0, 30.0], &[100.0, 200.0, 300.0]).unwrap();
        assert!((a - b).abs() < 1e-6);
    }

    #[test]
    fn malformed_vectors_have_no_score() {
        assert_eq!(cosine(&[], &[]), None);
        assert_eq!(cosine(&[1.0], &[1.0, 2.0]), None);
        assert_eq!(cosine(&[0.0, 0.0], &[1.0, 2.0]), None);
    }

    #[test]
    fn probability_clamps_and_never_claims_more_than_one() {
        assert_eq!(probability(0.78), 0.78);
        assert_eq!(probability(1.4), 1.0);
        assert_eq!(probability(-0.2), 0.0);
        assert_eq!(probability(f32::NAN), 0.0);
    }
}
