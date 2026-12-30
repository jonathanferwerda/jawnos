//! Runtime-dispatched SIMD kernels for the quantized vector index
//! (slice 5, job 00000881).
//!
//! [`crate::VectorIndex::search`] scores the int8-quantized shortlist and
//! reranks the exact candidates through these kernels. Each kernel has a
//! portable scalar path and an x86_64 AVX2+FMA path chosen at runtime with
//! `is_x86_feature_detected!`, so one binary runs the widest instruction set
//! the host offers without a compile-time target. The scalar path is the
//! reference: the SIMD cosine agrees with [`crate::cosine`] to within
//! floating-point rounding and leaves ranking and doc-id tie-breaking
//! unchanged.

/// The SIMD backend selected for this process: `"avx2+fma"` when both CPU
/// features are present on x86_64, else `"scalar"`.
pub fn backend() -> &'static str {
    #[cfg(target_arch = "x86_64")]
    {
        if has_avx2_fma() {
            return "avx2+fma";
        }
    }
    "scalar"
}

#[cfg(target_arch = "x86_64")]
fn has_avx2_fma() -> bool {
    std::arch::is_x86_feature_detected!("avx2") && std::arch::is_x86_feature_detected!("fma")
}

/// Dot product over the common length, as `f64` (the scalar reference).
pub fn dot(a: &[f32], b: &[f32]) -> f64 {
    let n = a.len().min(b.len());
    let mut acc = 0.0f64;
    for i in 0..n {
        acc += a[i] as f64 * b[i] as f64;
    }
    acc
}

fn dot_and_norms_scalar(a: &[f32], b: &[f32]) -> (f64, f64, f64) {
    let mut dot = 0.0f64;
    let mut na = 0.0f64;
    let mut nb = 0.0f64;
    for i in 0..a.len() {
        let x = a[i] as f64;
        let y = b[i] as f64;
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    (dot, na, nb)
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,fma")]
unsafe fn dot_and_norms_avx2(a: &[f32], b: &[f32]) -> (f64, f64, f64) {
    use std::arch::x86_64::*;
    let n = a.len();
    let mut i = 0usize;
    let mut vdot = _mm256_setzero_ps();
    let mut vna = _mm256_setzero_ps();
    let mut vnb = _mm256_setzero_ps();
    while i + 8 <= n {
        let va = _mm256_loadu_ps(a.as_ptr().add(i));
        let vb = _mm256_loadu_ps(b.as_ptr().add(i));
        vdot = _mm256_fmadd_ps(va, vb, vdot);
        vna = _mm256_fmadd_ps(va, va, vna);
        vnb = _mm256_fmadd_ps(vb, vb, vnb);
        i += 8;
    }
    let mut dot = hsum256(vdot) as f64;
    let mut na = hsum256(vna) as f64;
    let mut nb = hsum256(vnb) as f64;
    while i < n {
        let x = a[i] as f64;
        let y = b[i] as f64;
        dot += x * y;
        na += x * x;
        nb += y * y;
        i += 1;
    }
    (dot, na, nb)
}

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2,fma")]
unsafe fn hsum256(v: std::arch::x86_64::__m256) -> f32 {
    use std::arch::x86_64::*;
    let lo = _mm256_castps256_ps128(v);
    let hi = _mm256_extractf128_ps(v, 1);
    let sum = _mm_add_ps(lo, hi);
    let shuf = _mm_movehdup_ps(sum);
    let pair = _mm_add_ps(sum, shuf);
    let hi64 = _mm_movehl_ps(pair, pair);
    let total = _mm_add_ss(pair, hi64);
    _mm_cvtss_f32(total)
}

fn dot_and_norms(a: &[f32], b: &[f32]) -> (f64, f64, f64) {
    #[cfg(target_arch = "x86_64")]
    {
        if has_avx2_fma() {
            // SAFETY: has_avx2_fma() confirmed both target features, both
            // slices have the same length (the callers check it), and the
            // AVX2 loads stay inside that common length.
            return unsafe { dot_and_norms_avx2(a, b) };
        }
    }
    dot_and_norms_scalar(a, b)
}

/// Cosine similarity dispatched to the SIMD kernel. Mirrors
/// [`crate::cosine`]: 0 when the lengths differ, either slice is empty, or
/// either norm is zero.
pub fn cosine(a: &[f32], b: &[f32]) -> f64 {
    if a.len() != b.len() || a.is_empty() {
        return 0.0;
    }
    let (dot, na, nb) = dot_and_norms(a, b);
    if na == 0.0 || nb == 0.0 {
        0.0
    } else {
        dot / (na.sqrt() * nb.sqrt())
    }
}
