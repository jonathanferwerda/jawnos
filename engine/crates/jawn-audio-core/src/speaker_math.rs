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

/// One speaker turn reported by a diarizer, in seconds. `speaker` is a
/// local cluster id for this clip, not a person.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SpeakerSegment {
    pub start: f32,
    pub end: f32,
    pub speaker: i32,
}

/// One local speaker's audio gathered from its segments, ready to embed.
#[derive(Debug, Clone, PartialEq)]
pub struct SpeakerCluster {
    pub speaker: i32,
    pub samples: Vec<f32>,
    pub seconds: f32,
}

/// Concatenate the segments belonging to each local speaker into one timeline
/// per cluster. Bounds are clamped to the clip, and an empty, reversed or
/// non-finite segment is skipped, so a malformed diarizer line cannot panic or
/// read past the buffer. Overlapping segments are kept in both clusters; that
/// doubles that audio when two speakers talk over each other, which is the
/// honest first-slice limit in a busy room. The order is by speaker id.
pub fn cluster_samples(
    samples: &[f32],
    rate: i32,
    segments: &[SpeakerSegment],
) -> Vec<SpeakerCluster> {
    if rate <= 0 || samples.is_empty() || segments.is_empty() {
        return Vec::new();
    }
    let rate = f64::from(rate);
    let len = samples.len() as f64;
    let mut by_speaker: std::collections::BTreeMap<i32, (Vec<f32>, f64)> =
        std::collections::BTreeMap::new();
    for segment in segments {
        if !segment.start.is_finite() || !segment.end.is_finite() || segment.end <= segment.start {
            continue;
        }
        let start = (f64::from(segment.start) * rate).round().clamp(0.0, len) as usize;
        let end = (f64::from(segment.end) * rate).round().clamp(0.0, len) as usize;
        if end <= start {
            continue;
        }
        let entry = by_speaker
            .entry(segment.speaker)
            .or_insert_with(|| (Vec::new(), 0.0));
        entry.0.extend_from_slice(&samples[start..end]);
        entry.1 += (end - start) as f64 / rate;
    }
    by_speaker
        .into_iter()
        .filter(|(_, (samples, _))| !samples.is_empty())
        .map(|(speaker, (samples, seconds))| SpeakerCluster {
            speaker,
            samples,
            seconds: seconds as f32,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clusters_are_gathered_by_speaker_in_id_order() {
        let samples: Vec<f32> = (0..10).map(|n| n as f32).collect();
        let segments = [
            SpeakerSegment { start: 0.0, end: 0.3, speaker: 2 },
            SpeakerSegment { start: 0.3, end: 0.5, speaker: 1 },
            SpeakerSegment { start: 0.5, end: 1.0, speaker: 2 },
        ];
        let clusters = cluster_samples(&samples, 10, &segments);
        assert_eq!(clusters.len(), 2);
        assert_eq!(clusters[0].speaker, 1);
        assert_eq!(clusters[0].samples, vec![3.0, 4.0]);
        assert!((clusters[0].seconds - 0.2).abs() < 1e-6);
        assert_eq!(clusters[1].speaker, 2);
        assert_eq!(clusters[1].samples, vec![0.0, 1.0, 2.0, 5.0, 6.0, 7.0, 8.0, 9.0]);
        assert!((clusters[1].seconds - 0.8).abs() < 1e-6);
    }

    #[test]
    fn out_of_range_and_reversed_segments_are_ignored() {
        let samples = vec![1.0, 2.0, 3.0];
        let segments = [
            SpeakerSegment { start: -1.0, end: -0.5, speaker: 0 },
            SpeakerSegment { start: 0.0, end: 5.0, speaker: 0 },
            SpeakerSegment { start: 0.3, end: 0.1, speaker: 1 },
            SpeakerSegment { start: f32::NAN, end: 1.0, speaker: 2 },
        ];
        let clusters = cluster_samples(&samples, 10, &segments);
        assert_eq!(clusters.len(), 1);
        assert_eq!(clusters[0].speaker, 0);
        assert_eq!(clusters[0].samples, vec![1.0, 2.0, 3.0]);
    }

    #[test]
    fn no_segments_or_no_audio_is_empty() {
        assert!(cluster_samples(&[1.0], 10, &[]).is_empty());
        assert!(cluster_samples(&[], 10, &[SpeakerSegment { start: 0.0, end: 1.0, speaker: 0 }]).is_empty());
        assert!(cluster_samples(&[1.0], 0, &[SpeakerSegment { start: 0.0, end: 1.0, speaker: 0 }]).is_empty());
    }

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
