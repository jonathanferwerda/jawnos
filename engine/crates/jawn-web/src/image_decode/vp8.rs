//! Dependency-free VP8 keyframe decoder for lossy WebP (A7).
//!
//! Decodes the RFC 6386 keyframe path: partition arithmetic decoding, segment
//! and loop-filter headers, quantization, token probabilities, intra
//! prediction (4x4, 8x8 chroma and 16x16 luma), inverse DCT/WHT, the loop
//! filter and the fixed-point YUV-to-RGB conversion. Only still (key) frames
//! are supported; inter frames are refused.

use jawn_ui::{Color, ImageData};

use super::vp8_tables::*;
use super::{validate_dimensions, MAX_IMAGE_PIXELS};

const UNIFORM: u8 = 128;
const N_PLANE: usize = 4;
const N_BAND: usize = 8;
const N_CONTEXT: usize = 3;
const N_PROB: usize = 11;
const N_SEGMENT: usize = 4;
const N_REF_LF_DELTA: usize = 4;
const N_MODE_LF_DELTA: usize = 4;

const PLANE_Y1_WITH_Y2: usize = 0;
const PLANE_Y2: usize = 1;
const PLANE_UV: usize = 2;
const PLANE_Y1_SANS_Y2: usize = 3;

const PRED_DC: u8 = 0;
const PRED_TM: u8 = 1;
const PRED_VE: u8 = 2;
const PRED_HE: u8 = 3;
const PRED_RD: u8 = 4;
const PRED_VR: u8 = 5;
const PRED_LD: u8 = 6;
const PRED_VL: u8 = 7;
const PRED_HD: u8 = 8;
const PRED_HU: u8 = 9;
const PRED_DC_TOP: u8 = 10;
const PRED_DC_LEFT: u8 = 11;
const PRED_DC_TOP_LEFT: u8 = 12;

const COEFF_BASE_B: usize = 256;
const COEFF_BASE_R: usize = 320;
const COEFF_BASE_WHT: usize = 384;

const YBR_Y_X: usize = 8;
const YBR_Y_Y: usize = 1;
const YBR_B_X: usize = 8;
const YBR_B_Y: usize = 18;
const YBR_R_X: usize = 24;
const YBR_R_Y: usize = 18;

const UNPACK: [[u8; 4]; 16] = [
    [0, 0, 0, 0], [1, 0, 0, 0], [0, 1, 0, 0], [1, 1, 0, 0],
    [0, 0, 1, 0], [1, 0, 1, 0], [0, 1, 1, 0], [1, 1, 1, 0],
    [0, 0, 0, 1], [1, 0, 0, 1], [0, 1, 0, 1], [1, 1, 0, 1],
    [0, 0, 1, 1], [1, 0, 1, 1], [0, 1, 1, 1], [1, 1, 1, 1],
];

fn clip(value: i32, min: i32, max: i32) -> i32 {
    if value < min { min } else if value > max { max } else { value }
}

fn clip_byte(value: i32) -> u8 { clip(value, 0, 255) as u8 }
fn clamp15(value: i32) -> i32 { clip(value, -16, 15) }
fn clamp127(value: i32) -> i32 { clip(value, -128, 127) }

struct Partition<'a> {
    buf: &'a [u8],
    r: usize,
    range_m1: u32,
    bits: u32,
    n_bits: u8,
    unexpected_eof: bool,
}

impl<'a> Partition<'a> {
    fn new(buf: &'a [u8]) -> Partition<'a> {
        Partition { buf, r: 0, range_m1: 254, bits: 0, n_bits: 0, unexpected_eof: false }
    }
    fn read_bit(&mut self, prob: u8) -> bool {
        if self.n_bits < 8 {
            if self.r >= self.buf.len() { self.unexpected_eof = true; return false; }
            let x = self.buf[self.r] as u32;
            self.bits |= x << (8 - self.n_bits as u32);
            self.r += 1;
            self.n_bits += 8;
        }
        let split = ((self.range_m1 * prob as u32) >> 8) + 1;
        let bit = self.bits >= (split << 8);
        if bit { self.range_m1 -= split; self.bits -= split << 8; }
        else { self.range_m1 = split - 1; }
        if self.range_m1 < 127 {
            let index = self.range_m1 as usize;
            let shift = LUT_SHIFT[index] as u32;
            self.range_m1 = LUT_RANGE_M1[index] as u32;
            self.bits <<= shift;
            self.n_bits = self.n_bits.wrapping_sub(shift as u8);
        }
        bit
    }
    fn read_uint(&mut self, prob: u8, n: u8) -> u32 {
        let mut u = 0u32;
        for i in (0..n).rev() { if self.read_bit(prob) { u |= 1 << i; } }
        u
    }
    fn read_int(&mut self, prob: u8, n: u8) -> i32 {
        let u = self.read_uint(prob, n) as i32;
        if self.read_bit(prob) { -u } else { u }
    }
    fn read_optional_int(&mut self, prob: u8, n: u8) -> i32 {
        if !self.read_bit(prob) { 0 } else { self.read_int(prob, n) }
    }
}

#[derive(Clone, Copy, Default)]
struct FilterParam { level: i32, ilevel: i32, hlevel: i32, inner: bool }

#[derive(Clone, Copy, Default)]
struct Quant { y1: [i32; 2], y2: [i32; 2], uv: [i32; 2] }

#[derive(Clone, Copy, Default)]
struct MbState { pred: [u8; 4], nz_mask: u8, nz_y16: u8 }

fn pack(values: [u8; 4], shift: usize) -> u32 {
    ((values[0] as u32) | ((values[1] as u32) << 1)
        | ((values[2] as u32) << 2) | ((values[3] as u32) << 3)) << shift
}

fn parse_residuals4(
    r: &mut Partition,
    token_prob: &[u8],
    coeff: &mut [i16; 400],
    plane: usize,
    context: u8,
    quant: [i32; 2],
    skip_first: bool,
    coeff_base: usize,
) -> u8 {
    let prob_at = |band: usize, ctx: usize| -> [u8; 11] {
        let offset = ((plane * N_BAND + band) * N_CONTEXT + ctx) * N_PROB;
        let mut p = [0u8; 11];
        p.copy_from_slice(&token_prob[offset..offset + N_PROB]);
        p
    };
    let mut n = if skip_first { 1usize } else { 0usize };
    let mut p = prob_at(BANDS[n] as usize, context as usize);
    if !r.read_bit(p[0]) { return 0; }
    while n != 16 {
        n += 1;
        if !r.read_bit(p[1]) {
            p = prob_at(BANDS[n] as usize, 0);
            continue;
        }
        let v: u32;
        if !r.read_bit(p[2]) {
            v = 1;
            p = prob_at(BANDS[n] as usize, 1);
        } else {
            if !r.read_bit(p[3]) {
                if !r.read_bit(p[4]) { v = 2; } else { v = 3 + r.read_uint(p[5], 1); }
            } else if !r.read_bit(p[6]) {
                if !r.read_bit(p[7]) { v = 5 + r.read_uint(159, 1); }
                else { v = 7 + 2 * r.read_uint(165, 1) + r.read_uint(145, 1); }
            } else {
                let b1 = r.read_uint(p[8], 1) as usize;
                let b0 = r.read_uint(p[9 + b1], 1) as usize;
                let cat = 2 * b1 + b0;
                let mut value = 0u32;
                for i in 0..12 {
                    let cp = CAT3456[cat * 12 + i];
                    if cp == 0 { break; }
                    value *= 2;
                    value += r.read_uint(cp, 1);
                }
                v = value + 3 + (8u32 << cat);
            }
            p = prob_at(BANDS[n] as usize, 2);
        }
        let z = ZIGZAG[n - 1] as usize;
        let mut c = v as i32 * quant[if z > 0 { 1 } else { 0 }];
        if r.read_bit(UNIFORM) { c = -c; }
        coeff[coeff_base + z] = c as i16;
        if n == 16 || !r.read_bit(p[0]) { return 1; }
    }
    1
}

fn inverse_wht16(coeff: &mut [i16; 400]) {
    let mut m = [0i32; 16];
    for i in 0..4 {
        let a0 = coeff[384 + i] as i32 + coeff[384 + 12 + i] as i32;
        let a1 = coeff[384 + 4 + i] as i32 + coeff[384 + 8 + i] as i32;
        let a2 = coeff[384 + 4 + i] as i32 - coeff[384 + 8 + i] as i32;
        let a3 = coeff[384 + i] as i32 - coeff[384 + 12 + i] as i32;
        m[i] = a0 + a1;
        m[8 + i] = a0 - a1;
        m[4 + i] = a3 + a2;
        m[12 + i] = a3 - a2;
    }
    let mut out = 0usize;
    for i in 0..4 {
        let dc = m[i * 4] + 3;
        let a0 = dc + m[3 + i * 4];
        let a1 = m[1 + i * 4] + m[2 + i * 4];
        let a2 = m[1 + i * 4] - m[2 + i * 4];
        let a3 = dc - m[3 + i * 4];
        coeff[out] = ((a0 + a1) >> 3) as i16;
        coeff[out + 16] = ((a3 + a2) >> 3) as i16;
        coeff[out + 32] = ((a0 - a1) >> 3) as i16;
        coeff[out + 48] = ((a3 - a2) >> 3) as i16;
        out += 64;
    }
}

fn inverse_dct4(coeff: &[i16; 400], ybr: &mut [[u8; 32]; 26], y: usize, x: usize, base: usize) {
    const C1: i32 = 85627;
    const C2: i32 = 35468;
    let mut m = [[0i32; 4]; 4];
    for i in 0..4 {
        let a = coeff[base + i] as i32 + coeff[base + i + 8] as i32;
        let b = coeff[base + i] as i32 - coeff[base + i + 8] as i32;
        let c = ((coeff[base + i + 4] as i32 * C2) >> 16)
            - ((coeff[base + i + 12] as i32 * C1) >> 16);
        let d = ((coeff[base + i + 4] as i32 * C1) >> 16)
            + ((coeff[base + i + 12] as i32 * C2) >> 16);
        m[i][0] = a + d;
        m[i][1] = b + c;
        m[i][2] = b - c;
        m[i][3] = a - d;
    }
    for j in 0..4 {
        let dc = m[0][j] + 4;
        let a = dc + m[2][j];
        let b = dc - m[2][j];
        let c = ((m[1][j] * C2) >> 16) - ((m[3][j] * C1) >> 16);
        let d = ((m[1][j] * C1) >> 16) + ((m[3][j] * C2) >> 16);
        ybr[y + j][x] = clip_byte(ybr[y + j][x] as i32 + ((a + d) >> 3));
        ybr[y + j][x + 1] = clip_byte(ybr[y + j][x + 1] as i32 + ((b + c) >> 3));
        ybr[y + j][x + 2] = clip_byte(ybr[y + j][x + 2] as i32 + ((b - c) >> 3));
        ybr[y + j][x + 3] = clip_byte(ybr[y + j][x + 3] as i32 + ((a - d) >> 3));
    }
}

fn inverse_dct4_dc(coeff: &[i16; 400], ybr: &mut [[u8; 32]; 26], y: usize, x: usize, base: usize) {
    let dc = (coeff[base] as i32 + 4) >> 3;
    for j in 0..4 {
        for i in 0..4 {
            ybr[y + j][x + i] = clip_byte(ybr[y + j][x + i] as i32 + dc);
        }
    }
}

fn inverse_dct8(coeff: &[i16; 400], ybr: &mut [[u8; 32]; 26], y: usize, x: usize, base: usize) {
    inverse_dct4(coeff, ybr, y, x, base);
    inverse_dct4(coeff, ybr, y, x + 4, base + 16);
    inverse_dct4(coeff, ybr, y + 4, x, base + 32);
    inverse_dct4(coeff, ybr, y + 4, x + 4, base + 48);
}

fn inverse_dct8_dc(coeff: &[i16; 400], ybr: &mut [[u8; 32]; 26], y: usize, x: usize, base: usize) {
    inverse_dct4_dc(coeff, ybr, y, x, base);
    inverse_dct4_dc(coeff, ybr, y, x + 4, base + 16);
    inverse_dct4_dc(coeff, ybr, y + 4, x, base + 32);
    inverse_dct4_dc(coeff, ybr, y + 4, x + 4, base + 48);
}

fn check_top_left_pred(mbx: usize, mby: usize, mode: u8) -> u8 {
    if mode != PRED_DC { return mode; }
    if mbx == 0 {
        if mby == 0 { return PRED_DC_TOP_LEFT; }
        return PRED_DC_LEFT;
    }
    if mby == 0 { return PRED_DC_TOP; }
    PRED_DC
}

fn pred_4(mode: u8, y: usize, x: usize, ybr: &mut [[u8; 32]; 26]) {
    match mode {
        PRED_DC => {
            let mut sum = 4u32;
            for i in 0..4 { sum += ybr[y - 1][x + i] as u32; }
            for j in 0..4 { sum += ybr[y + j][x - 1] as u32; }
            let avg = (sum / 8) as u8;
            for j in 0..4 { for i in 0..4 { ybr[y + j][x + i] = avg; } }
        }
        PRED_TM => {
            let delta0 = -(ybr[y - 1][x - 1] as i32);
            for j in 0..4 {
                let delta1 = delta0 + ybr[y + j][x - 1] as i32;
                for i in 0..4 {
                    ybr[y + j][x + i] = clip_byte(delta1 + ybr[y - 1][x + i] as i32);
                }
            }
        }
        PRED_VE => {
            let a = ybr[y - 1][x - 1] as i32;
            let b = ybr[y - 1][x] as i32;
            let c = ybr[y - 1][x + 1] as i32;
            let d = ybr[y - 1][x + 2] as i32;
            let e = ybr[y - 1][x + 3] as i32;
            let f = ybr[y - 1][x + 4] as i32;
            let abc = ((a + 2 * b + c + 2) / 4) as u8;
            let bcd = ((b + 2 * c + d + 2) / 4) as u8;
            let cde = ((c + 2 * d + e + 2) / 4) as u8;
            let def = ((d + 2 * e + f + 2) / 4) as u8;
            for j in 0..4 {
                ybr[y + j][x] = abc; ybr[y + j][x + 1] = bcd;
                ybr[y + j][x + 2] = cde; ybr[y + j][x + 3] = def;
            }
        }
        PRED_HE => {
            let s = ybr[y + 3][x - 1] as i32;
            let r = ybr[y + 2][x - 1] as i32;
            let q = ybr[y + 1][x - 1] as i32;
            let p = ybr[y][x - 1] as i32;
            let a = ybr[y - 1][x - 1] as i32;
            let ssr = ((s + 2 * s + r + 2) / 4) as u8;
            let srq = ((s + 2 * r + q + 2) / 4) as u8;
            let rqp = ((r + 2 * q + p + 2) / 4) as u8;
            let apq = ((a + 2 * p + q + 2) / 4) as u8;
            for i in 0..4 {
                ybr[y][x + i] = apq; ybr[y + 1][x + i] = rqp;
                ybr[y + 2][x + i] = srq; ybr[y + 3][x + i] = ssr;
            }
        }
        PRED_RD => {
            let s = ybr[y + 3][x - 1] as i32;
            let r = ybr[y + 2][x - 1] as i32;
            let q = ybr[y + 1][x - 1] as i32;
            let p = ybr[y][x - 1] as i32;
            let a = ybr[y - 1][x - 1] as i32;
            let b = ybr[y - 1][x] as i32;
            let c = ybr[y - 1][x + 1] as i32;
            let d = ybr[y - 1][x + 2] as i32;
            let e = ybr[y - 1][x + 3] as i32;
            let srq = ((s + 2 * r + q + 2) / 4) as u8;
            let rqp = ((r + 2 * q + p + 2) / 4) as u8;
            let qpa = ((q + 2 * p + a + 2) / 4) as u8;
            let pab = ((p + 2 * a + b + 2) / 4) as u8;
            let abc = ((a + 2 * b + c + 2) / 4) as u8;
            let bcd = ((b + 2 * c + d + 2) / 4) as u8;
            let cde = ((c + 2 * d + e + 2) / 4) as u8;
            ybr[y][x] = pab; ybr[y][x + 1] = abc; ybr[y][x + 2] = bcd; ybr[y][x + 3] = cde;
            ybr[y + 1][x] = qpa; ybr[y + 1][x + 1] = pab; ybr[y + 1][x + 2] = abc; ybr[y + 1][x + 3] = bcd;
            ybr[y + 2][x] = rqp; ybr[y + 2][x + 1] = qpa; ybr[y + 2][x + 2] = pab; ybr[y + 2][x + 3] = abc;
            ybr[y + 3][x] = srq; ybr[y + 3][x + 1] = rqp; ybr[y + 3][x + 2] = qpa; ybr[y + 3][x + 3] = pab;
        }
        PRED_VR => {
            let r = ybr[y + 2][x - 1] as i32;
            let q = ybr[y + 1][x - 1] as i32;
            let p = ybr[y][x - 1] as i32;
            let a = ybr[y - 1][x - 1] as i32;
            let b = ybr[y - 1][x] as i32;
            let c = ybr[y - 1][x + 1] as i32;
            let d = ybr[y - 1][x + 2] as i32;
            let e = ybr[y - 1][x + 3] as i32;
            let ab = ((a + b + 1) / 2) as u8;
            let bc = ((b + c + 1) / 2) as u8;
            let cd = ((c + d + 1) / 2) as u8;
            let de = ((d + e + 1) / 2) as u8;
            let rqp = ((r + 2 * q + p + 2) / 4) as u8;
            let qpa = ((q + 2 * p + a + 2) / 4) as u8;
            let pab = ((p + 2 * a + b + 2) / 4) as u8;
            let abc = ((a + 2 * b + c + 2) / 4) as u8;
            let bcd = ((b + 2 * c + d + 2) / 4) as u8;
            let cde = ((c + 2 * d + e + 2) / 4) as u8;
            ybr[y][x] = ab; ybr[y][x + 1] = bc; ybr[y][x + 2] = cd; ybr[y][x + 3] = de;
            ybr[y + 1][x] = pab; ybr[y + 1][x + 1] = abc; ybr[y + 1][x + 2] = bcd; ybr[y + 1][x + 3] = cde;
            ybr[y + 2][x] = qpa; ybr[y + 2][x + 1] = ab; ybr[y + 2][x + 2] = bc; ybr[y + 2][x + 3] = cd;
            ybr[y + 3][x] = rqp; ybr[y + 3][x + 1] = pab; ybr[y + 3][x + 2] = abc; ybr[y + 3][x + 3] = bcd;
        }
        PRED_LD => {
            let a = ybr[y - 1][x] as i32;
            let b = ybr[y - 1][x + 1] as i32;
            let c = ybr[y - 1][x + 2] as i32;
            let d = ybr[y - 1][x + 3] as i32;
            let e = ybr[y - 1][x + 4] as i32;
            let f = ybr[y - 1][x + 5] as i32;
            let g = ybr[y - 1][x + 6] as i32;
            let h = ybr[y - 1][x + 7] as i32;
            let abc = ((a + 2 * b + c + 2) / 4) as u8;
            let bcd = ((b + 2 * c + d + 2) / 4) as u8;
            let cde = ((c + 2 * d + e + 2) / 4) as u8;
            let def = ((d + 2 * e + f + 2) / 4) as u8;
            let efg = ((e + 2 * f + g + 2) / 4) as u8;
            let fgh = ((f + 2 * g + h + 2) / 4) as u8;
            let ghh = ((g + 2 * h + h + 2) / 4) as u8;
            ybr[y][x] = abc; ybr[y][x + 1] = bcd; ybr[y][x + 2] = cde; ybr[y][x + 3] = def;
            ybr[y + 1][x] = bcd; ybr[y + 1][x + 1] = cde; ybr[y + 1][x + 2] = def; ybr[y + 1][x + 3] = efg;
            ybr[y + 2][x] = cde; ybr[y + 2][x + 1] = def; ybr[y + 2][x + 2] = efg; ybr[y + 2][x + 3] = fgh;
            ybr[y + 3][x] = def; ybr[y + 3][x + 1] = efg; ybr[y + 3][x + 2] = fgh; ybr[y + 3][x + 3] = ghh;
        }
        PRED_VL => {
            let a = ybr[y - 1][x] as i32;
            let b = ybr[y - 1][x + 1] as i32;
            let c = ybr[y - 1][x + 2] as i32;
            let d = ybr[y - 1][x + 3] as i32;
            let e = ybr[y - 1][x + 4] as i32;
            let f = ybr[y - 1][x + 5] as i32;
            let g = ybr[y - 1][x + 6] as i32;
            let h = ybr[y - 1][x + 7] as i32;
            let ab = ((a + b + 1) / 2) as u8;
            let bc = ((b + c + 1) / 2) as u8;
            let cd = ((c + d + 1) / 2) as u8;
            let de = ((d + e + 1) / 2) as u8;
            let abc = ((a + 2 * b + c + 2) / 4) as u8;
            let bcd = ((b + 2 * c + d + 2) / 4) as u8;
            let cde = ((c + 2 * d + e + 2) / 4) as u8;
            let def = ((d + 2 * e + f + 2) / 4) as u8;
            let efg = ((e + 2 * f + g + 2) / 4) as u8;
            let fgh = ((f + 2 * g + h + 2) / 4) as u8;
            ybr[y][x] = ab; ybr[y][x + 1] = bc; ybr[y][x + 2] = cd; ybr[y][x + 3] = de;
            ybr[y + 1][x] = abc; ybr[y + 1][x + 1] = bcd; ybr[y + 1][x + 2] = cde; ybr[y + 1][x + 3] = def;
            ybr[y + 2][x] = bc; ybr[y + 2][x + 1] = cd; ybr[y + 2][x + 2] = de; ybr[y + 2][x + 3] = efg;
            ybr[y + 3][x] = bcd; ybr[y + 3][x + 1] = cde; ybr[y + 3][x + 2] = def; ybr[y + 3][x + 3] = fgh;
        }
        PRED_HD => {
            let s = ybr[y + 3][x - 1] as i32;
            let r = ybr[y + 2][x - 1] as i32;
            let q = ybr[y + 1][x - 1] as i32;
            let p = ybr[y][x - 1] as i32;
            let a = ybr[y - 1][x - 1] as i32;
            let b = ybr[y - 1][x] as i32;
            let c = ybr[y - 1][x + 1] as i32;
            let d = ybr[y - 1][x + 2] as i32;
            let sr = ((s + r + 1) / 2) as u8;
            let rq = ((r + q + 1) / 2) as u8;
            let qp = ((q + p + 1) / 2) as u8;
            let pa = ((p + a + 1) / 2) as u8;
            let srq = ((s + 2 * r + q + 2) / 4) as u8;
            let rqp = ((r + 2 * q + p + 2) / 4) as u8;
            let qpa = ((q + 2 * p + a + 2) / 4) as u8;
            let pab = ((p + 2 * a + b + 2) / 4) as u8;
            let abc = ((a + 2 * b + c + 2) / 4) as u8;
            let bcd = ((b + 2 * c + d + 2) / 4) as u8;
            ybr[y][x] = pa; ybr[y][x + 1] = pab; ybr[y][x + 2] = abc; ybr[y][x + 3] = bcd;
            ybr[y + 1][x] = qp; ybr[y + 1][x + 1] = qpa; ybr[y + 1][x + 2] = pa; ybr[y + 1][x + 3] = pab;
            ybr[y + 2][x] = rq; ybr[y + 2][x + 1] = rqp; ybr[y + 2][x + 2] = qp; ybr[y + 2][x + 3] = qpa;
            ybr[y + 3][x] = sr; ybr[y + 3][x + 1] = srq; ybr[y + 3][x + 2] = rq; ybr[y + 3][x + 3] = rqp;
        }
        PRED_HU => {
            let s = ybr[y + 3][x - 1] as i32;
            let r = ybr[y + 2][x - 1] as i32;
            let q = ybr[y + 1][x - 1] as i32;
            let p = ybr[y][x - 1] as i32;
            let pq = ((p + q + 1) / 2) as u8;
            let qr = ((q + r + 1) / 2) as u8;
            let rs = ((r + s + 1) / 2) as u8;
            let pqr = ((p + 2 * q + r + 2) / 4) as u8;
            let qrs = ((q + 2 * r + s + 2) / 4) as u8;
            let rss = ((r + 2 * s + s + 2) / 4) as u8;
            let sss = s as u8;
            ybr[y][x] = pq; ybr[y][x + 1] = pqr; ybr[y][x + 2] = qr; ybr[y][x + 3] = qrs;
            ybr[y + 1][x] = qr; ybr[y + 1][x + 1] = qrs; ybr[y + 1][x + 2] = rs; ybr[y + 1][x + 3] = rss;
            ybr[y + 2][x] = rs; ybr[y + 2][x + 1] = rss; ybr[y + 2][x + 2] = sss; ybr[y + 2][x + 3] = sss;
            ybr[y + 3][x] = sss; ybr[y + 3][x + 1] = sss; ybr[y + 3][x + 2] = sss; ybr[y + 3][x + 3] = sss;
        }
        _ => {}
    }
}

fn pred_large(mode: u8, size: usize, y: usize, x: usize, ybr: &mut [[u8; 32]; 26]) {
    match mode {
        PRED_DC => {
            let mut sum = size as u32;
            for i in 0..size { sum += ybr[y - 1][x + i] as u32; }
            for j in 0..size { sum += ybr[y + j][x - 1] as u32; }
            let avg = (sum / (2 * size as u32)) as u8;
            for j in 0..size { for i in 0..size { ybr[y + j][x + i] = avg; } }
        }
        PRED_TM => {
            let delta0 = -(ybr[y - 1][x - 1] as i32);
            for j in 0..size {
                let delta1 = delta0 + ybr[y + j][x - 1] as i32;
                for i in 0..size {
                    ybr[y + j][x + i] = clip_byte(delta1 + ybr[y - 1][x + i] as i32);
                }
            }
        }
        PRED_VE => {
            for j in 0..size { for i in 0..size { ybr[y + j][x + i] = ybr[y - 1][x + i]; } }
        }
        PRED_HE => {
            for j in 0..size { for i in 0..size { ybr[y + j][x + i] = ybr[y + j][x - 1]; } }
        }
        PRED_DC_TOP => {
            let mut sum = size as u32 / 2;
            for j in 0..size { sum += ybr[y + j][x - 1] as u32; }
            let avg = (sum / size as u32) as u8;
            for j in 0..size { for i in 0..size { ybr[y + j][x + i] = avg; } }
        }
        PRED_DC_LEFT => {
            let mut sum = size as u32 / 2;
            for i in 0..size { sum += ybr[y - 1][x + i] as u32; }
            let avg = (sum / size as u32) as u8;
            for j in 0..size { for i in 0..size { ybr[y + j][x + i] = avg; } }
        }
        PRED_DC_TOP_LEFT => {
            for j in 0..size { for i in 0..size { ybr[y + j][x + i] = 0x80; } }
        }
        _ => {}
    }
}

struct Vp8Decoder<'a> {
    width: usize,
    height: usize,
    mbw: usize,
    mbh: usize,
    segment_use: bool,
    segment_update_map: bool,
    segment_relative: bool,
    seg_quant: [i32; N_SEGMENT],
    seg_filter: [i32; N_SEGMENT],
    seg_prob: [u8; 3],
    filter_simple: bool,
    filter_level: i32,
    filter_sharpness: i32,
    filter_use_delta: bool,
    ref_lf_delta: [i32; N_REF_LF_DELTA],
    mode_lf_delta: [i32; N_MODE_LF_DELTA],
    per_seg_level: [i32; N_SEGMENT],
    filter_params: [[FilterParam; 2]; N_SEGMENT],
    per_mb_filter: Vec<FilterParam>,
    quant: [Quant; N_SEGMENT],
    token_prob: Vec<u8>,
    use_skip_prob: bool,
    skip_prob: u8,
    fp: Partition<'a>,
    rest: &'a [u8],
    op: Vec<Option<Partition<'a>>>,
    n_op: usize,
    ybr: [[u8; 32]; 26],
    coeff: [i16; 400],
    up_mb: Vec<MbState>,
    left_mb: MbState,
    segment: usize,
    use_pred_y16: bool,
    pred_y16: u8,
    pred_c8: u8,
    pred_y4: [[u8; 4]; 4],
    nz_dc_mask: u32,
    nz_ac_mask: u32,
    y: Vec<u8>,
    u: Vec<u8>,
    v: Vec<u8>,
    y_stride: usize,
    c_stride: usize,
}

impl<'a> Vp8Decoder<'a> {
    #[allow(clippy::too_many_arguments)]
    fn new(
        width: usize, height: usize, mbw: usize, mbh: usize,
        y_stride: usize, c_stride: usize, first: &'a [u8], rest: &'a [u8],
    ) -> Vp8Decoder<'a> {
        Vp8Decoder {
            width, height, mbw, mbh,
            segment_use: false, segment_update_map: false, segment_relative: false,
            seg_quant: [0; N_SEGMENT], seg_filter: [0; N_SEGMENT], seg_prob: [0xff; 3],
            filter_simple: false, filter_level: 0, filter_sharpness: 0, filter_use_delta: false,
            ref_lf_delta: [0; N_REF_LF_DELTA], mode_lf_delta: [0; N_MODE_LF_DELTA],
            per_seg_level: [0; N_SEGMENT],
            filter_params: [[FilterParam::default(); 2]; N_SEGMENT],
            per_mb_filter: vec![FilterParam::default(); mbw * mbh],
            quant: [Quant::default(); N_SEGMENT],
            token_prob: DEFAULT_TOKEN_PROB.to_vec(),
            use_skip_prob: false, skip_prob: 0,
            fp: Partition::new(first), rest, op: Vec::new(), n_op: 1,
            ybr: [[0u8; 32]; 26], coeff: [0i16; 400],
            up_mb: vec![MbState::default(); mbw], left_mb: MbState::default(), segment: 0,
            use_pred_y16: false, pred_y16: 0, pred_c8: 0, pred_y4: [[0; 4]; 4],
            nz_dc_mask: 0, nz_ac_mask: 0,
            y: vec![0u8; y_stride * mbh * 16],
            u: vec![0u8; c_stride * mbh * 8],
            v: vec![0u8; c_stride * mbh * 8],
            y_stride, c_stride,
        }
    }

    fn parse_headers(&mut self) -> Result<(), String> {
        self.fp.read_bit(UNIFORM);
        self.fp.read_bit(UNIFORM);
        self.parse_segment_header();
        self.parse_filter_header();
        self.parse_other_partitions()?;
        self.parse_quant();
        self.fp.read_bit(UNIFORM);
        self.parse_token_prob();
        self.use_skip_prob = self.fp.read_bit(UNIFORM);
        if self.use_skip_prob { self.skip_prob = self.fp.read_uint(UNIFORM, 8) as u8; }
        if self.fp.unexpected_eof { return Err("VP8 first partition is truncated".to_string()); }
        Ok(())
    }

    fn parse_segment_header(&mut self) {
        self.segment_use = self.fp.read_bit(UNIFORM);
        if !self.segment_use { self.segment_update_map = false; return; }
        self.segment_update_map = self.fp.read_bit(UNIFORM);
        if self.fp.read_bit(UNIFORM) {
            self.segment_relative = !self.fp.read_bit(UNIFORM);
            for i in 0..N_SEGMENT { self.seg_quant[i] = self.fp.read_optional_int(UNIFORM, 7); }
            for i in 0..N_SEGMENT { self.seg_filter[i] = self.fp.read_optional_int(UNIFORM, 6); }
        }
        if !self.segment_update_map { return; }
        for i in 0..3 {
            if self.fp.read_bit(UNIFORM) { self.seg_prob[i] = self.fp.read_uint(UNIFORM, 8) as u8; }
            else { self.seg_prob[i] = 0xff; }
        }
    }

    fn parse_filter_header(&mut self) {
        self.filter_simple = self.fp.read_bit(UNIFORM);
        self.filter_level = self.fp.read_uint(UNIFORM, 6) as i32;
        self.filter_sharpness = self.fp.read_uint(UNIFORM, 3) as i32;
        self.filter_use_delta = self.fp.read_bit(UNIFORM);
        if self.filter_use_delta && self.fp.read_bit(UNIFORM) {
            for i in 0..N_REF_LF_DELTA { self.ref_lf_delta[i] = self.fp.read_optional_int(UNIFORM, 6); }
            for i in 0..N_MODE_LF_DELTA { self.mode_lf_delta[i] = self.fp.read_optional_int(UNIFORM, 6); }
        }
        if self.filter_level == 0 { return; }
        if self.segment_use {
            for i in 0..N_SEGMENT {
                let mut strength = self.seg_filter[i];
                if self.segment_relative { strength += self.filter_level; }
                self.per_seg_level[i] = strength;
            }
        } else {
            self.per_seg_level[0] = self.filter_level;
        }
        self.compute_filter_params();
    }

    fn parse_other_partitions(&mut self) -> Result<(), String> {
        self.n_op = 1usize << self.fp.read_uint(UNIFORM, 2);
        let length_bytes = 3 * (self.n_op - 1);
        if self.rest.len() < length_bytes { return Err("VP8 partition lengths are truncated".to_string()); }
        let mut lens = vec![0usize; self.n_op];
        let mut remaining = self.rest.len() - length_bytes;
        for i in 0..self.n_op - 1 {
            let pl = self.rest[3 * i] as usize
                | ((self.rest[3 * i + 1] as usize) << 8)
                | ((self.rest[3 * i + 2] as usize) << 16);
            if pl > remaining { return Err("VP8 partition length is too large".to_string()); }
            lens[i] = pl;
            remaining -= pl;
        }
        if (1usize << 24) <= remaining { return Err("VP8 token partition is too large".to_string()); }
        lens[self.n_op - 1] = remaining;
        let token_data = &self.rest[length_bytes..];
        let mut offset = 0usize;
        let mut ops = Vec::with_capacity(self.n_op);
        for len in lens.iter().take(self.n_op) {
            let end = offset + *len;
            ops.push(Some(Partition::new(&token_data[offset..end])));
            offset = end;
        }
        self.op = ops;
        Ok(())
    }

    fn parse_quant(&mut self) {
        let base_q0 = self.fp.read_uint(UNIFORM, 7) as i32;
        let dqy1dc = self.fp.read_optional_int(UNIFORM, 4);
        let dqy2dc = self.fp.read_optional_int(UNIFORM, 4);
        let dqy2ac = self.fp.read_optional_int(UNIFORM, 4);
        let dquvdc = self.fp.read_optional_int(UNIFORM, 4);
        let dquvac = self.fp.read_optional_int(UNIFORM, 4);
        for i in 0..N_SEGMENT {
            let mut q = base_q0;
            if self.segment_use {
                if self.segment_relative { q += self.seg_quant[i]; } else { q = self.seg_quant[i]; }
            }
            let y1_dc = DEQUANT_DC[clip(q + dqy1dc, 0, 127) as usize] as i32;
            let y1_ac = DEQUANT_AC[clip(q, 0, 127) as usize] as i32;
            let y2_dc = DEQUANT_DC[clip(q + dqy2dc, 0, 127) as usize] as i32 * 2;
            let mut y2_ac = DEQUANT_AC[clip(q + dqy2ac, 0, 127) as usize] as i32 * 155 / 100;
            if y2_ac < 8 { y2_ac = 8; }
            let uv_dc = DEQUANT_DC[clip(q + dquvdc, 0, 117) as usize] as i32;
            let uv_ac = DEQUANT_AC[clip(q + dquvac, 0, 127) as usize] as i32;
            self.quant[i] = Quant { y1: [y1_dc, y1_ac], y2: [y2_dc, y2_ac], uv: [uv_dc, uv_ac] };
        }
    }

    fn parse_token_prob(&mut self) {
        let mut index = 0usize;
        for _plane in 0..N_PLANE {
            for _band in 0..N_BAND {
                for _context in 0..N_CONTEXT {
                    for _prob in 0..N_PROB {
                        if self.fp.read_bit(TOKEN_PROB_UPDATE_PROB[index]) {
                            self.token_prob[index] = self.fp.read_uint(UNIFORM, 8) as u8;
                        }
                        index += 1;
                    }
                }
            }
        }
    }

    fn compute_filter_params(&mut self) {
        for i in 0..N_SEGMENT {
            let mut base_level = self.filter_level;
            if self.segment_use {
                base_level = self.seg_filter[i];
                if self.segment_relative { base_level += self.filter_level; }
            }
            for j in 0..2 {
                let mut p = FilterParam::default();
                p.inner = j != 0;
                let mut level = base_level;
                if self.filter_use_delta {
                    level += self.ref_lf_delta[0];
                    if j != 0 { level += self.mode_lf_delta[0]; }
                }
                if level <= 0 { self.filter_params[i][j] = p; continue; }
                if level > 63 { level = 63; }
                let mut ilevel = level;
                if self.filter_sharpness > 0 {
                    if self.filter_sharpness > 4 { ilevel >>= 2; } else { ilevel >>= 1; }
                    let limit = 9 - self.filter_sharpness;
                    if ilevel > limit { ilevel = limit; }
                }
                if ilevel < 1 { ilevel = 1; }
                p.ilevel = ilevel;
                p.level = 2 * level + ilevel;
                p.hlevel = if level < 15 { 0 } else if level < 40 { 1 } else { 2 };
                self.filter_params[i][j] = p;
            }
        }
    }

    fn parse_pred_mode_y16(&mut self, mbx: usize) {
        let p = if !self.fp.read_bit(156) {
            if !self.fp.read_bit(163) { PRED_DC } else { PRED_VE }
        } else if !self.fp.read_bit(128) { PRED_HE } else { PRED_TM };
        for i in 0..4 { self.up_mb[mbx].pred[i] = p; self.left_mb.pred[i] = p; }
        self.pred_y16 = p;
    }

    fn parse_pred_mode_c8(&mut self) {
        self.pred_c8 = if !self.fp.read_bit(142) { PRED_DC }
            else if !self.fp.read_bit(114) { PRED_VE }
            else if !self.fp.read_bit(183) { PRED_HE }
            else { PRED_TM };
    }

    fn parse_pred_mode_y4(&mut self, mbx: usize) {
        for j in 0..4 {
            let mut p = self.left_mb.pred[j];
            for i in 0..4 {
                let up_mode = self.up_mb[mbx].pred[i] as usize;
                let base = (up_mode * 10 + p as usize) * 9;
                let next = if !self.fp.read_bit(PRED_PROB[base]) { PRED_DC }
                    else if !self.fp.read_bit(PRED_PROB[base + 1]) { PRED_TM }
                    else if !self.fp.read_bit(PRED_PROB[base + 2]) { PRED_VE }
                    else if !self.fp.read_bit(PRED_PROB[base + 3]) {
                        if !self.fp.read_bit(PRED_PROB[base + 4]) { PRED_HE }
                        else if !self.fp.read_bit(PRED_PROB[base + 5]) { PRED_RD }
                        else { PRED_VR }
                    } else if !self.fp.read_bit(PRED_PROB[base + 6]) { PRED_LD }
                    else if !self.fp.read_bit(PRED_PROB[base + 7]) { PRED_VL }
                    else if !self.fp.read_bit(PRED_PROB[base + 8]) { PRED_HD }
                    else { PRED_HU };
                p = next;
                self.pred_y4[j][i] = p;
                self.up_mb[mbx].pred[i] = p;
            }
            self.left_mb.pred[j] = p;
        }
    }

    fn prepare_ybr(&mut self, mbx: usize, mby: usize) {
        if mbx == 0 {
            for y in 0..17 { self.ybr[y][7] = 0x81; }
            for y in 17..26 { self.ybr[y][7] = 0x81; self.ybr[y][23] = 0x81; }
        } else {
            for y in 0..17 { self.ybr[y][7] = self.ybr[y][23]; }
            for y in 17..26 { self.ybr[y][7] = self.ybr[y][15]; self.ybr[y][23] = self.ybr[y][31]; }
        }
        if mby == 0 {
            for x in 7..28 { self.ybr[0][x] = 0x7f; }
            for x in 7..16 { self.ybr[17][x] = 0x7f; }
            for x in 23..32 { self.ybr[17][x] = 0x7f; }
        } else {
            for i in 0..16 {
                self.ybr[0][8 + i] = self.y[(16 * mby - 1) * self.y_stride + 16 * mbx + i];
            }
            for i in 0..8 {
                self.ybr[17][8 + i] = self.u[(8 * mby - 1) * self.c_stride + 8 * mbx + i];
                self.ybr[17][24 + i] = self.v[(8 * mby - 1) * self.c_stride + 8 * mbx + i];
            }
            if mbx == self.mbw - 1 {
                let value = self.y[(16 * mby - 1) * self.y_stride + 16 * mbx + 15];
                for i in 16..20 { self.ybr[0][8 + i] = value; }
            } else {
                for i in 16..20 {
                    self.ybr[0][8 + i] = self.y[(16 * mby - 1) * self.y_stride + 16 * mbx + i];
                }
            }
        }
        for y in (4..16).step_by(4) {
            for x in 24..28 { self.ybr[y][x] = self.ybr[0][x]; }
        }
    }

    fn parse_residuals(&mut self, mbx: usize, mby: usize) -> bool {
        let op_idx = mby & (self.n_op - 1);
        let mut part = self.op[op_idx].take().expect("VP8 partition");
        let token_prob = self.token_prob.clone();
        let quant = self.quant[self.segment];
        let use_y16 = self.use_pred_y16;
        let mut left_nz_y16 = self.left_mb.nz_y16;
        let mut up_nz_y16 = self.up_mb[mbx].nz_y16;
        let mut plane = PLANE_Y1_SANS_Y2;
        if use_y16 {
            let nz = parse_residuals4(&mut part, &token_prob, &mut self.coeff, PLANE_Y2,
                left_nz_y16 + up_nz_y16, quant.y2, false, COEFF_BASE_WHT);
            left_nz_y16 = nz;
            up_nz_y16 = nz;
            inverse_wht16(&mut self.coeff);
            plane = PLANE_Y1_WITH_Y2;
        }
        let mut nz_dc = [0u8; 4];
        let mut nz_ac = [0u8; 4];
        let mut nz_dc_mask = 0u32;
        let mut nz_ac_mask = 0u32;
        let mut coeff_base = 0usize;
        let mut lnz = UNPACK[(self.left_mb.nz_mask & 0x0f) as usize];
        let mut unz = UNPACK[(self.up_mb[mbx].nz_mask & 0x0f) as usize];
        for y in 0..4 {
            let mut nz = lnz[y];
            for x in 0..4 {
                nz = parse_residuals4(&mut part, &token_prob, &mut self.coeff, plane,
                    nz + unz[x], quant.y1, use_y16, coeff_base);
                unz[x] = nz;
                nz_ac[x] = nz;
                nz_dc[x] = u8::from(self.coeff[coeff_base] != 0);
                coeff_base += 16;
            }
            lnz[y] = nz;
            nz_dc_mask |= pack(nz_dc, y * 4);
            nz_ac_mask |= pack(nz_ac, y * 4);
        }
        let mut lnz_mask = pack(lnz, 0);
        let mut unz_mask = pack(unz, 0);
        lnz = UNPACK[(self.left_mb.nz_mask >> 4) as usize];
        unz = UNPACK[(self.up_mb[mbx].nz_mask >> 4) as usize];
        for c in (0..4).step_by(2) {
            for y in 0..2 {
                let mut nz = lnz[y + c];
                for x in 0..2 {
                    nz = parse_residuals4(&mut part, &token_prob, &mut self.coeff, PLANE_UV,
                        nz + unz[x + c], quant.uv, false, coeff_base);
                    unz[x + c] = nz;
                    nz_ac[y * 2 + x] = nz;
                    nz_dc[y * 2 + x] = u8::from(self.coeff[coeff_base] != 0);
                    coeff_base += 16;
                }
                lnz[y + c] = nz;
            }
            nz_dc_mask |= pack(nz_dc, 16 + c * 2);
            nz_ac_mask |= pack(nz_ac, 16 + c * 2);
        }
        lnz_mask |= pack(lnz, 4);
        unz_mask |= pack(unz, 4);
        self.op[op_idx] = Some(part);
        self.left_mb.nz_y16 = left_nz_y16;
        self.up_mb[mbx].nz_y16 = up_nz_y16;
        self.left_mb.nz_mask = lnz_mask as u8;
        self.up_mb[mbx].nz_mask = unz_mask as u8;
        self.nz_dc_mask = nz_dc_mask;
        self.nz_ac_mask = nz_ac_mask;
        nz_dc_mask == 0 && nz_ac_mask == 0
    }
}

impl<'a> Vp8Decoder<'a> {
    fn reconstruct_macroblock(&mut self, mbx: usize, mby: usize) {
        if self.use_pred_y16 {
            let p = check_top_left_pred(mbx, mby, self.pred_y16);
            pred_large(p, 16, YBR_Y_Y, YBR_Y_X, &mut self.ybr);
            for j in 0..4 {
                for i in 0..4 {
                    let n = 4 * j + i;
                    let y = 4 * j + 1;
                    let x = 4 * i + 8;
                    let mask = 1u32 << n;
                    if self.nz_ac_mask & mask != 0 {
                        inverse_dct4(&self.coeff, &mut self.ybr, y, x, 16 * n);
                    } else if self.nz_dc_mask & mask != 0 {
                        inverse_dct4_dc(&self.coeff, &mut self.ybr, y, x, 16 * n);
                    }
                }
            }
        } else {
            for j in 0..4 {
                for i in 0..4 {
                    let n = 4 * j + i;
                    let y = 4 * j + 1;
                    let x = 4 * i + 8;
                    pred_4(self.pred_y4[j][i], y, x, &mut self.ybr);
                    let mask = 1u32 << n;
                    if self.nz_ac_mask & mask != 0 {
                        inverse_dct4(&self.coeff, &mut self.ybr, y, x, 16 * n);
                    } else if self.nz_dc_mask & mask != 0 {
                        inverse_dct4_dc(&self.coeff, &mut self.ybr, y, x, 16 * n);
                    }
                }
            }
        }
        let p = check_top_left_pred(mbx, mby, self.pred_c8);
        pred_large(p, 8, YBR_B_Y, YBR_B_X, &mut self.ybr);
        if self.nz_ac_mask & 0x0f0000 != 0 {
            inverse_dct8(&self.coeff, &mut self.ybr, YBR_B_Y, YBR_B_X, COEFF_BASE_B);
        } else if self.nz_dc_mask & 0x0f0000 != 0 {
            inverse_dct8_dc(&self.coeff, &mut self.ybr, YBR_B_Y, YBR_B_X, COEFF_BASE_B);
        }
        pred_large(p, 8, YBR_R_Y, YBR_R_X, &mut self.ybr);
        if self.nz_ac_mask & 0xf00000 != 0 {
            inverse_dct8(&self.coeff, &mut self.ybr, YBR_R_Y, YBR_R_X, COEFF_BASE_R);
        } else if self.nz_dc_mask & 0xf00000 != 0 {
            inverse_dct8_dc(&self.coeff, &mut self.ybr, YBR_R_Y, YBR_R_X, COEFF_BASE_R);
        }
    }

    fn reconstruct(&mut self, mbx: usize, mby: usize) -> bool {
        if self.segment_update_map {
            if !self.fp.read_bit(self.seg_prob[0]) {
                self.segment = self.fp.read_uint(self.seg_prob[1], 1) as usize;
            } else {
                self.segment = self.fp.read_uint(self.seg_prob[2], 1) as usize + 2;
            }
        }
        let skip_header = if self.use_skip_prob { self.fp.read_bit(self.skip_prob) } else { false };
        self.coeff = [0i16; 400];
        self.prepare_ybr(mbx, mby);
        self.use_pred_y16 = self.fp.read_bit(145);
        if self.use_pred_y16 { self.parse_pred_mode_y16(mbx); } else { self.parse_pred_mode_y4(mbx); }
        self.parse_pred_mode_c8();
        let mut skip = skip_header;
        if !skip {
            skip = self.parse_residuals(mbx, mby);
        } else {
            if self.use_pred_y16 {
                self.left_mb.nz_y16 = 0;
                self.up_mb[mbx].nz_y16 = 0;
            }
            self.left_mb.nz_mask = 0;
            self.up_mb[mbx].nz_mask = 0;
            self.nz_dc_mask = 0;
            self.nz_ac_mask = 0;
        }
        self.reconstruct_macroblock(mbx, mby);
        for row in 0..16 {
            let dst = (mby * 16 + row) * self.y_stride + mbx * 16;
            let src = self.ybr[YBR_Y_Y + row][YBR_Y_X..YBR_Y_X + 16].to_vec();
            self.y[dst..dst + 16].copy_from_slice(&src);
        }
        for row in 0..8 {
            let dst = (mby * 8 + row) * self.c_stride + mbx * 8;
            let src_u = self.ybr[YBR_B_Y + row][YBR_B_X..YBR_B_X + 8].to_vec();
            self.u[dst..dst + 8].copy_from_slice(&src_u);
            let src_v = self.ybr[YBR_R_Y + row][YBR_R_X..YBR_R_X + 8].to_vec();
            self.v[dst..dst + 8].copy_from_slice(&src_v);
        }
        skip
    }

    fn decode_frame(&mut self) -> Result<(), String> {
        for mbx in 0..self.mbw { self.up_mb[mbx] = MbState::default(); }
        for mby in 0..self.mbh {
            self.left_mb = MbState::default();
            for mbx in 0..self.mbw {
                let skip = self.reconstruct(mbx, mby);
                let mode_index = if self.use_pred_y16 { 0 } else { 1 };
                let mut fs = self.filter_params[self.segment][mode_index];
                fs.inner = fs.inner || !skip;
                self.per_mb_filter[self.mbw * mby + mbx] = fs;
            }
        }
        if self.fp.unexpected_eof { return Err("VP8 first partition is truncated".to_string()); }
        for op in self.op.iter() {
            if op.as_ref().map(|p| p.unexpected_eof).unwrap_or(false) {
                return Err("VP8 token partition is truncated".to_string());
            }
        }
        if self.filter_level != 0 {
            if self.filter_simple { self.simple_filter(); } else { self.normal_filter(); }
        }
        Ok(())
    }

    fn simple_filter(&mut self) {
        for mby in 0..self.mbh {
            for mbx in 0..self.mbw {
                let f = self.per_mb_filter[self.mbw * mby + mbx];
                if f.level == 0 { continue; }
                let l = f.level;
                let y_index = ((mby * self.y_stride + mbx) * 16) as isize;
                let y_step = self.y_stride as isize;
                if mbx > 0 { filter2(&mut self.y, l + 4, y_index, y_step, 1); }
                if f.inner {
                    filter2(&mut self.y, l, y_index + 4, y_step, 1);
                    filter2(&mut self.y, l, y_index + 8, y_step, 1);
                    filter2(&mut self.y, l, y_index + 12, y_step, 1);
                }
                if mby > 0 { filter2(&mut self.y, l + 4, y_index, 1, y_step); }
                if f.inner {
                    filter2(&mut self.y, l, y_index + y_step * 4, 1, y_step);
                    filter2(&mut self.y, l, y_index + y_step * 8, 1, y_step);
                    filter2(&mut self.y, l, y_index + y_step * 12, 1, y_step);
                }
            }
        }
    }

    fn normal_filter(&mut self) {
        for mby in 0..self.mbh {
            for mbx in 0..self.mbw {
                let f = self.per_mb_filter[self.mbw * mby + mbx];
                if f.level == 0 { continue; }
                let (l, il, hl) = (f.level, f.ilevel, f.hlevel);
                let y_index = ((mby * self.y_stride + mbx) * 16) as isize;
                let c_index = ((mby * self.c_stride + mbx) * 8) as isize;
                let y_step = self.y_stride as isize;
                let c_step = self.c_stride as isize;
                if mbx > 0 {
                    filter246(&mut self.y, 16, l + 4, il, hl, y_index, y_step, 1, false);
                    filter246(&mut self.u, 8, l + 4, il, hl, c_index, c_step, 1, false);
                    filter246(&mut self.v, 8, l + 4, il, hl, c_index, c_step, 1, false);
                }
                if f.inner {
                    filter246(&mut self.y, 16, l, il, hl, y_index + 4, y_step, 1, true);
                    filter246(&mut self.y, 16, l, il, hl, y_index + 8, y_step, 1, true);
                    filter246(&mut self.y, 16, l, il, hl, y_index + 12, y_step, 1, true);
                    filter246(&mut self.u, 8, l, il, hl, c_index + 4, c_step, 1, true);
                    filter246(&mut self.v, 8, l, il, hl, c_index + 4, c_step, 1, true);
                }
                if mby > 0 {
                    filter246(&mut self.y, 16, l + 4, il, hl, y_index, 1, y_step, false);
                    filter246(&mut self.u, 8, l + 4, il, hl, c_index, 1, c_step, false);
                    filter246(&mut self.v, 8, l + 4, il, hl, c_index, 1, c_step, false);
                }
                if f.inner {
                    filter246(&mut self.y, 16, l, il, hl, y_index + y_step * 4, 1, y_step, true);
                    filter246(&mut self.y, 16, l, il, hl, y_index + y_step * 8, 1, y_step, true);
                    filter246(&mut self.y, 16, l, il, hl, y_index + y_step * 12, 1, y_step, true);
                    filter246(&mut self.u, 8, l, il, hl, c_index + c_step * 4, 1, c_step, true);
                    filter246(&mut self.v, 8, l, il, hl, c_index + c_step * 4, 1, c_step, true);
                }
            }
        }
    }

    fn to_image(&self) -> Result<ImageData, String> {
        let h_pad = self.mbh * 16;
        let w_pad = self.y_stride;
        let c_rows = self.mbh * 8;
        let cw = self.c_stride;
        let mut rows: Vec<Vec<Color>> = Vec::with_capacity(h_pad);
        {
            let y0 = &self.y[0..self.y_stride];
            let u0 = &self.u[0..cw];
            let v0 = &self.v[0..cw];
            let (top, _) = upsample_line_pair(y0, None, u0, v0, u0, v0, w_pad);
            rows.push(top);
        }
        let mut k = 0usize;
        while k + 1 < c_rows {
            let top_row = 1 + 2 * k;
            if top_row + 1 >= h_pad {
                break;
            }
            let top_y = &self.y[top_row * self.y_stride..(top_row + 1) * self.y_stride];
            let bot_y = &self.y[(top_row + 1) * self.y_stride..(top_row + 2) * self.y_stride];
            let top_u = &self.u[k * cw..(k + 1) * cw];
            let top_v = &self.v[k * cw..(k + 1) * cw];
            let cur_u = &self.u[(k + 1) * cw..(k + 2) * cw];
            let cur_v = &self.v[(k + 1) * cw..(k + 2) * cw];
            let (r_top, r_bot) = upsample_line_pair(top_y, Some(bot_y), top_u, top_v, cur_u, cur_v, w_pad);
            rows.push(r_top);
            rows.push(r_bot.unwrap_or_default());
            k += 1;
        }
        if rows.len() < h_pad {
            let last = c_rows - 1;
            let y_last = &self.y[(h_pad - 1) * self.y_stride..h_pad * self.y_stride];
            let u_last = &self.u[last * cw..(last + 1) * cw];
            let v_last = &self.v[last * cw..(last + 1) * cw];
            let (top, _) = upsample_line_pair(y_last, None, u_last, v_last, u_last, v_last, w_pad);
            rows.push(top);
        }
        let mut pixels = Vec::with_capacity(self.width * self.height);
        for y in 0..self.height {
            for x in 0..self.width {
                pixels.push(rows[y][x]);
            }
        }
        Ok(ImageData { width: self.width as u32, height: self.height as u32, pixels })
    }
}

fn uv_pixel(y: u8, u: i32, v: i32) -> Color {
    Color::rgba(yuv_to_r(y as i32, v), yuv_to_g(y as i32, u, v), yuv_to_b(y as i32, u), 255)
}

fn upsample_line_pair(
    top_y: &[u8],
    bottom_y: Option<&[u8]>,
    top_u: &[u8],
    top_v: &[u8],
    cur_u: &[u8],
    cur_v: &[u8],
    len: usize,
) -> (Vec<Color>, Option<Vec<Color>>) {
    let mut top = Vec::with_capacity(len);
    let mut bottom = if bottom_y.is_some() { Some(Vec::with_capacity(len)) } else { None };
    if len == 0 {
        return (top, bottom);
    }
    let last_pair = (len - 1) >> 1;
    let mut tl_u = top_u[0] as i32;
    let mut tl_v = top_v[0] as i32;
    let mut l_u = cur_u[0] as i32;
    let mut l_v = cur_v[0] as i32;
    top.push(uv_pixel(top_y[0], (3 * tl_u + l_u + 2) >> 2, (3 * tl_v + l_v + 2) >> 2));
    if let Some(ref mut bot) = bottom {
        let by = bottom_y.unwrap();
        bot.push(uv_pixel(by[0], (3 * l_u + tl_u + 2) >> 2, (3 * l_v + tl_v + 2) >> 2));
    }
    for x in 1..=last_pair {
        let t_u = top_u[x] as i32;
        let t_v = top_v[x] as i32;
        let c_u = cur_u[x] as i32;
        let c_v = cur_v[x] as i32;
        let diag_12_u = (tl_u + 3 * t_u + 3 * l_u + c_u + 8) >> 3;
        let diag_12_v = (tl_v + 3 * t_v + 3 * l_v + c_v + 8) >> 3;
        let diag_03_u = (3 * tl_u + t_u + l_u + 3 * c_u + 8) >> 3;
        let diag_03_v = (3 * tl_v + t_v + l_v + 3 * c_v + 8) >> 3;
        top.push(uv_pixel(top_y[2 * x - 1], (diag_12_u + tl_u) >> 1, (diag_12_v + tl_v) >> 1));
        top.push(uv_pixel(top_y[2 * x], (diag_03_u + t_u) >> 1, (diag_03_v + t_v) >> 1));
        if let Some(ref mut bot) = bottom {
            let by = bottom_y.unwrap();
            bot.push(uv_pixel(by[2 * x - 1], (diag_03_u + l_u) >> 1, (diag_03_v + l_v) >> 1));
            bot.push(uv_pixel(by[2 * x], (diag_12_u + c_u) >> 1, (diag_12_v + c_v) >> 1));
        }
        tl_u = t_u;
        tl_v = t_v;
        l_u = c_u;
        l_v = c_v;
    }
    if len % 2 == 0 && len > 1 {
        let x = len - 1;
        top.push(uv_pixel(top_y[x], (3 * tl_u + l_u + 2) >> 2, (3 * tl_v + l_v + 2) >> 2));
        if let Some(ref mut bot) = bottom {
            let by = bottom_y.unwrap();
            bot.push(uv_pixel(by[x], (3 * l_u + tl_u + 2) >> 2, (3 * l_v + tl_v + 2) >> 2));
        }
    }
    (top, bottom)
}

fn filter2(pix: &mut [u8], level: i32, mut index: isize, i_step: isize, j_step: isize) {
    for _ in 0..16 {
        let p1 = pix[(index - 2 * j_step) as usize] as i32;
        let p0 = pix[(index - j_step) as usize] as i32;
        let q0 = pix[index as usize] as i32;
        let q1 = pix[(index + j_step) as usize] as i32;
        if ((p0 - q0).abs() << 1) + ((p1 - q1).abs() >> 1) > level {
            index += i_step;
            continue;
        }
        let a = 3 * (q0 - p0) + clamp127(p1 - q1);
        let a1 = clamp15((a + 4) >> 3);
        let a2 = clamp15((a + 3) >> 3);
        pix[(index - j_step) as usize] = clip_byte(p0 + a2);
        pix[index as usize] = clip_byte(q0 - a1);
        index += i_step;
    }
}

#[allow(clippy::too_many_arguments)]
fn filter246(
    pix: &mut [u8], count: usize, level: i32, ilevel: i32, hlevel: i32,
    mut index: isize, i_step: isize, j_step: isize, four_not_six: bool,
) {
    for _ in 0..count {
        let p3 = pix[(index - 4 * j_step) as usize] as i32;
        let p2 = pix[(index - 3 * j_step) as usize] as i32;
        let p1 = pix[(index - 2 * j_step) as usize] as i32;
        let p0 = pix[(index - j_step) as usize] as i32;
        let q0 = pix[index as usize] as i32;
        let q1 = pix[(index + j_step) as usize] as i32;
        let q2 = pix[(index + 2 * j_step) as usize] as i32;
        let q3 = pix[(index + 3 * j_step) as usize] as i32;
        if ((p0 - q0).abs() << 1) + ((p1 - q1).abs() >> 1) > level {
            index += i_step;
            continue;
        }
        if (p3 - p2).abs() > ilevel || (p2 - p1).abs() > ilevel || (p1 - p0).abs() > ilevel
            || (q1 - q0).abs() > ilevel || (q2 - q1).abs() > ilevel || (q3 - q2).abs() > ilevel {
            index += i_step;
            continue;
        }
        if (p1 - p0).abs() > hlevel || (q1 - q0).abs() > hlevel {
            let a = 3 * (q0 - p0) + clamp127(p1 - q1);
            let a1 = clamp15((a + 4) >> 3);
            let a2 = clamp15((a + 3) >> 3);
            pix[(index - j_step) as usize] = clip_byte(p0 + a2);
            pix[index as usize] = clip_byte(q0 - a1);
        } else if four_not_six {
            let a = 3 * (q0 - p0);
            let a1 = clamp15((a + 4) >> 3);
            let a2 = clamp15((a + 3) >> 3);
            let a3 = (a1 + 1) >> 1;
            pix[(index - 2 * j_step) as usize] = clip_byte(p1 + a3);
            pix[(index - j_step) as usize] = clip_byte(p0 + a2);
            pix[index as usize] = clip_byte(q0 - a1);
            pix[(index + j_step) as usize] = clip_byte(q1 - a3);
        } else {
            let a = clamp127(3 * (q0 - p0) + clamp127(p1 - q1));
            let a1 = (27 * a + 63) >> 7;
            let a2 = (18 * a + 63) >> 7;
            let a3 = (9 * a + 63) >> 7;
            pix[(index - 3 * j_step) as usize] = clip_byte(p2 + a3);
            pix[(index - 2 * j_step) as usize] = clip_byte(p1 + a2);
            pix[(index - j_step) as usize] = clip_byte(p0 + a1);
            pix[index as usize] = clip_byte(q0 - a1);
            pix[(index + j_step) as usize] = clip_byte(q1 - a2);
            pix[(index + 2 * j_step) as usize] = clip_byte(q2 - a3);
        }
        index += i_step;
    }
}

fn mult_hi(value: i32, coeff: i32) -> i32 { (value * coeff) >> 8 }

fn yuv_clip8(value: i32) -> u8 {
    if (value & !(((256 << 6) - 1) as i32)) == 0 { (value >> 6) as u8 }
    else if value < 0 { 0 } else { 255 }
}

fn yuv_to_r(y: i32, v: i32) -> u8 {
    yuv_clip8(mult_hi(y, 19077) + mult_hi(v, 26149) - 14234)
}

fn yuv_to_g(y: i32, u: i32, v: i32) -> u8 {
    yuv_clip8(mult_hi(y, 19077) - mult_hi(u, 6419) - mult_hi(v, 13320) + 8708)
}

fn yuv_to_b(y: i32, u: i32) -> u8 {
    yuv_clip8(mult_hi(y, 19077) + mult_hi(u, 33050) - 17685)
}

pub(crate) fn decode_vp8(data: &[u8]) -> Result<ImageData, String> {
    if data.len() < 10 { return Err("VP8 frame is truncated".to_string()); }
    let b0 = data[0];
    if b0 & 1 != 0 { return Err("VP8 non-keyframe is not supported".to_string()); }
    let first_part_len = ((b0 as usize) >> 5)
        | ((data[1] as usize) << 3)
        | ((data[2] as usize) << 11);
    if data[3] != 0x9d || data[4] != 0x01 || data[5] != 0x2a {
        return Err("VP8 invalid format".to_string());
    }
    let width = (((data[7] & 0x3f) as usize) << 8) | data[6] as usize;
    let height = (((data[9] & 0x3f) as usize) << 8) | data[8] as usize;
    validate_dimensions(width as u32, height as u32)?;
    let mbw = (width + 15) >> 4;
    let mbh = (height + 15) >> 4;
    let y_stride = mbw * 16;
    let c_stride = mbw * 8;
    if y_stride.checked_mul(mbh * 16).map_or(true, |n| n > MAX_IMAGE_PIXELS) {
        return Err("VP8 image is too large".to_string());
    }
    let rest_start = 10 + first_part_len;
    if rest_start > data.len() { return Err("VP8 first partition is truncated".to_string()); }
    let first = &data[10..rest_start];
    let rest = &data[rest_start..];
    let mut decoder = Vp8Decoder::new(width, height, mbw, mbh, y_stride, c_stride, first, rest);
    decoder.parse_headers()?;
    decoder.decode_frame()?;
    decoder.to_image()
}
