//! Dependency-free sfnt/TrueType loading, metrics and glyph rasterization.
//!
//! This is the Rust text stack's font layer: a TrueType (`sfnt`) parser that
//! reads the table directory, `cmap` (format 4 and 12), `hmtx` advances and
//! `glyf` outlines, flattens quadratic curves and rasterizes glyphs with
//! nonzero winding and 4x4 supersampled antialiasing. No Cairo, Pango,
//! HarfBuzz or FreeType is involved. [`FontStack`] walks an ordered chain of
//! fonts so a character the primary face lacks falls back to the next one.

use std::collections::HashMap;
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

/// A font parsing or loading failure.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct FontError(pub String);

impl fmt::Display for FontError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.0)
    }
}

impl std::error::Error for FontError {}

fn err(message: &str) -> FontError {
    FontError(message.to_string())
}

fn u16_at(data: &[u8], off: usize) -> Result<u16, FontError> {
    let bytes = data
        .get(off..off + 2)
        .ok_or_else(|| err("font data is truncated"))?;
    Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
}

fn i16_at(data: &[u8], off: usize) -> Result<i16, FontError> {
    Ok(u16_at(data, off)? as i16)
}

fn u32_at(data: &[u8], off: usize) -> Result<u32, FontError> {
    let bytes = data
        .get(off..off + 4)
        .ok_or_else(|| err("font data is truncated"))?;
    Ok(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
}

fn scale_round(value: i32, px: i32, units_per_em: i32) -> i32 {
    let upem = units_per_em.max(1) as i64;
    let px = px.max(1) as i64;
    ((value as i64 * px + upem / 2) / upem) as i32
}

/// One cmap subtable chosen for lookup.
#[derive(Debug, Clone, Copy)]
struct CmapTable {
    offset: usize,
    format: u16,
}

/// One glyph outline point in font units.
#[derive(Debug, Clone, Copy)]
struct RawPoint {
    x: f32,
    y: f32,
    on: bool,
}

/// A rasterized glyph: an 8-bit coverage bitmap plus its placement from the
/// pen origin and baseline.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RasterGlyph {
    /// Bitmap width in pixels.
    pub width: u32,
    /// Bitmap height in pixels.
    pub height: u32,
    /// Horizontal offset from the pen origin to the bitmap's left edge.
    pub left: i32,
    /// Vertical offset from the baseline to the bitmap's top edge (negative
    /// above the baseline).
    pub top: i32,
    /// The glyph's advance width in pixels.
    pub advance: i32,
    /// `width * height` coverage values (`0..=255`), row-major.
    pub alpha: Vec<u8>,
}

impl RasterGlyph {
    fn empty(advance: i32) -> RasterGlyph {
        RasterGlyph {
            width: 0,
            height: 0,
            left: 0,
            top: 0,
            advance,
            alpha: Vec::new(),
        }
    }

    pub fn alpha_at(&self, x: u32, y: u32) -> u8 {
        if x >= self.width || y >= self.height {
            return 0;
        }
        self.alpha[(y as usize) * (self.width as usize) + (x as usize)]
    }

    pub fn coverage_sum(&self) -> u64 {
        self.alpha.iter().map(|&value| value as u64).sum()
    }

    /// True when the rasterizer produced at least one partially covered
    /// (antialiased) pixel.
    pub fn has_partial_coverage(&self) -> bool {
        self.alpha.iter().any(|&value| value > 0 && value < 255)
    }

    pub fn opaque_pixels(&self) -> usize {
        self.alpha.iter().filter(|&&value| value > 0).count()
    }
}

/// One loaded TrueType font face.
#[derive(Debug, Clone)]
pub struct Font {
    data: Vec<u8>,
    units_per_em: u16,
    ascender: i16,
    descender: i16,
    line_gap: i16,
    num_glyphs: u16,
    num_h_metrics: u16,
    hmtx: usize,
    cmap: CmapTable,
    loca: Option<usize>,
    glyf: Option<usize>,
    index_to_loc_format: i16,
    kern_pairs: Vec<(u16, u16, i16)>,
}

impl Font {
    /// Parse a TrueType (`sfnt`) font from its bytes.
    pub fn from_bytes(data: Vec<u8>) -> Result<Font, FontError> {
        if data.len() < 12 {
            return Err(err("font is too short to hold an sfnt header"));
        }
        let version = u32_at(&data, 0)?;
        if version != 0x0001_0000 && version != 0x7472_7565 {
            return Err(err("font is not a TrueType sfnt (unsupported sfnt version)"));
        }
        let num_tables = u16_at(&data, 4)? as usize;
        let mut tables: Vec<([u8; 4], usize, usize)> = Vec::with_capacity(num_tables);
        for index in 0..num_tables {
            let rec = 12 + index * 16;
            let tag_bytes = data
                .get(rec..rec + 4)
                .ok_or_else(|| err("font table directory is truncated"))?;
            let tag = [tag_bytes[0], tag_bytes[1], tag_bytes[2], tag_bytes[3]];
            let offset = u32_at(&data, rec + 8)? as usize;
            let length = u32_at(&data, rec + 12)? as usize;
            if offset > data.len() || offset.saturating_add(length) > data.len() {
                continue;
            }
            tables.push((tag, offset, length));
        }
        let table = |tag: &[u8; 4]| tables.iter().find(|(t, _, _)| t == tag).copied();
        let head = table(b"head").ok_or_else(|| err("font has no head table"))?.1;
        let hhea = table(b"hhea").ok_or_else(|| err("font has no hhea table"))?.1;
        let maxp = table(b"maxp").ok_or_else(|| err("font has no maxp table"))?.1;
        let hmtx = table(b"hmtx").ok_or_else(|| err("font has no hmtx table"))?.1;
        let cmap_dir = table(b"cmap").ok_or_else(|| err("font has no cmap table"))?.1;
        let units_per_em = u16_at(&data, head + 18)?;
        if units_per_em == 0 {
            return Err(err("font head declares unitsPerEm 0"));
        }
        let index_to_loc_format = i16_at(&data, head + 50)?;
        let ascender = i16_at(&data, hhea + 4)?;
        let descender = i16_at(&data, hhea + 6)?;
        let line_gap = i16_at(&data, hhea + 8)?;
        let num_h_metrics = u16_at(&data, hhea + 34)?;
        if num_h_metrics == 0 {
            return Err(err("font hhea declares no horizontal metrics"));
        }
        let num_glyphs = u16_at(&data, maxp + 4)?;
        if num_glyphs == 0 {
            return Err(err("font maxp declares no glyphs"));
        }
        let cmap = choose_cmap(&data, cmap_dir)?;
        let loca = table(b"loca").map(|(_, off, _)| off);
        let glyf = table(b"glyf").map(|(_, off, _)| off);
        let kern_pairs = table(b"kern")
            .map(|(_, off, len)| parse_kern(&data, off, len))
            .unwrap_or_default();
        Ok(Font {
            data,
            units_per_em,
            ascender,
            descender,
            line_gap,
            num_glyphs,
            num_h_metrics,
            hmtx,
            cmap,
            loca,
            glyf,
            index_to_loc_format,
            kern_pairs,
        })
    }

    /// Load and parse a font file.
    pub fn load(path: impl AsRef<Path>) -> Result<Font, FontError> {
        let path = path.as_ref();
        let data = fs::read(path)
            .map_err(|error| FontError(format!("cannot read {}: {error}", path.display())))?;
        Font::from_bytes(data)
    }

    pub fn units_per_em(&self) -> u16 {
        self.units_per_em
    }

    pub fn ascender(&self) -> i16 {
        self.ascender
    }

    pub fn descender(&self) -> i16 {
        self.descender
    }

    pub fn line_gap(&self) -> i16 {
        self.line_gap
    }

    pub fn num_glyphs(&self) -> u16 {
        self.num_glyphs
    }

    /// The glyph id for `ch` from the Unicode cmap, when the face covers it.
    pub fn glyph_index(&self, ch: char) -> Option<u16> {
        let code = ch as u32;
        if code > 0x10FFFF {
            return None;
        }
        let gid = match self.cmap.format {
            12 => format12_lookup(&self.data, self.cmap.offset, code),
            4 => {
                if code > 0xFFFF {
                    None
                } else {
                    format4_lookup(&self.data, self.cmap.offset, code as u16)
                }
            }
            _ => None,
        }?;
        if gid == 0 || gid >= self.num_glyphs {
            None
        } else {
            Some(gid)
        }
    }

    /// The advance width of `gid` in font units (`hmtx`).
    pub fn advance_units(&self, gid: u16) -> u16 {
        let index = gid.min(self.num_h_metrics.saturating_sub(1)) as usize;
        u16_at(&self.data, self.hmtx + index * 4).unwrap_or(0)
    }

    /// The advance of `ch` in font units, when `ch` has a glyph.
    pub fn advance_units_for_char(&self, ch: char) -> Option<u16> {
        self.glyph_index(ch).map(|gid| self.advance_units(gid))
    }

    /// The `kern` format-0 pair adjustment for two glyph ids, in font units.
    pub fn kerning_units(&self, left: u16, right: u16) -> i16 {
        self.kern_pairs
            .binary_search_by(|&(l, r, _)| (l, r).cmp(&(left, right)))
            .map(|index| self.kern_pairs[index].2)
            .unwrap_or(0)
    }

    /// The `kern` pair adjustment for two characters of this face.
    pub fn kerning_for_chars(&self, left: char, right: char) -> i16 {
        match (self.glyph_index(left), self.glyph_index(right)) {
            (Some(left), Some(right)) => self.kerning_units(left, right),
            _ => 0,
        }
    }

    /// Scale a font-unit value to pixels (rounded to the nearest pixel).
    pub fn units_to_px(&self, units: i32, px_size: i32) -> i32 {
        scale_round(units, px_size, self.units_per_em as i32)
    }

    /// The advance width of `gid` in pixels at `px_size`.
    pub fn glyph_advance_px(&self, gid: u16, px_size: i32) -> i32 {
        self.units_to_px(self.advance_units(gid) as i32, px_size)
    }

    /// The advance width of `ch` in pixels at `px_size`, when `ch` has a
    /// glyph.
    pub fn advance_px(&self, ch: char, px_size: i32) -> Option<i32> {
        self.glyph_index(ch)
            .map(|gid| self.glyph_advance_px(gid, px_size))
    }

    pub fn ascent_px(&self, px_size: i32) -> i32 {
        self.units_to_px(self.ascender as i32, px_size)
    }

    pub fn descent_px(&self, px_size: i32) -> i32 {
        self.units_to_px(self.descender as i32, px_size)
    }

    pub fn line_height_px(&self, px_size: i32) -> i32 {
        self.ascent_px(px_size) - self.descent_px(px_size)
            + self.units_to_px(self.line_gap as i32, px_size)
    }

    /// Rasterize `ch` at `px_size` pixels, when the face covers it.
    pub fn rasterize_char(&self, ch: char, px_size: i32) -> Option<RasterGlyph> {
        let gid = self.glyph_index(ch)?;
        Some(self.rasterize_glyph(gid, px_size))
    }

    /// Rasterize one glyph id at `px_size` pixels: flatten the `glyf` outline
    /// to polygons, then sample a 4x4 grid per pixel with nonzero winding.
    pub fn rasterize_glyph(&self, gid: u16, px_size: i32) -> RasterGlyph {
        let px = px_size.max(1);
        let advance = self.glyph_advance_px(gid, px);
        let contours = match self.raw_outline(gid, 0) {
            Some(contours) if !contours.is_empty() => contours,
            _ => return RasterGlyph::empty(advance),
        };
        let scale = px as f32 / self.units_per_em.max(1) as f32;
        let polygons = flatten_contours(&contours, scale);
        if polygons.is_empty() {
            return RasterGlyph::empty(advance);
        }
        let mut min_x = f32::INFINITY;
        let mut max_x = f32::NEG_INFINITY;
        let mut min_y = f32::INFINITY;
        let mut max_y = f32::NEG_INFINITY;
        for polygon in &polygons {
            for &(x, y) in polygon {
                min_x = min_x.min(x);
                max_x = max_x.max(x);
                min_y = min_y.min(y);
                max_y = max_y.max(y);
            }
        }
        if !min_x.is_finite() || !max_x.is_finite() || !min_y.is_finite() || !max_y.is_finite() {
            return RasterGlyph::empty(advance);
        }
        let left = min_x.floor() as i32;
        let top = min_y.floor() as i32;
        let right = max_x.ceil() as i32;
        let bottom = max_y.ceil() as i32;
        let width = (right - left).max(0) as u32;
        let height = (bottom - top).max(0) as u32;
        if width == 0 || height == 0 {
            return RasterGlyph::empty(advance);
        }
        const SUB: i32 = 4;
        const SAMPLES: u32 = (SUB * SUB) as u32;
        let inv = 1.0 / SUB as f32;
        let mut alpha = vec![0u8; (width as usize) * (height as usize)];
        for row in 0..height as i32 {
            for col in 0..width as i32 {
                let mut covered = 0u32;
                for sy in 0..SUB {
                    for sx in 0..SUB {
                        let px_x = (left + col) as f32 + (sx as f32 + 0.5) * inv;
                        let px_y = (top + row) as f32 + (sy as f32 + 0.5) * inv;
                        if winding_nonzero(&polygons, px_x, px_y) {
                            covered += 1;
                        }
                    }
                }
                if covered > 0 {
                    alpha[(row as usize) * (width as usize) + (col as usize)] =
                        ((covered * 255) / SAMPLES) as u8;
                }
            }
        }
        RasterGlyph {
            width,
            height,
            left,
            top,
            advance,
            alpha,
        }
    }

    fn glyph_data(&self, gid: u16) -> Option<(usize, usize)> {
        let loca = self.loca?;
        let glyf = self.glyf?;
        if gid >= self.num_glyphs {
            return None;
        }
        let (start, end) = if self.index_to_loc_format == 0 {
            let start = u16_at(&self.data, loca + (gid as usize) * 2).ok()? as usize * 2;
            let end = u16_at(&self.data, loca + (gid as usize + 1) * 2).ok()? as usize * 2;
            (start, end)
        } else {
            let start = u32_at(&self.data, loca + (gid as usize) * 4).ok()? as usize;
            let end = u32_at(&self.data, loca + (gid as usize + 1) * 4).ok()? as usize;
            (start, end)
        };
        if end <= start {
            return Some((glyf, glyf));
        }
        let start = glyf.checked_add(start)?;
        let end = glyf.checked_add(end)?;
        if end > self.data.len() {
            return None;
        }
        Some((start, end))
    }

    fn raw_outline(&self, gid: u16, depth: u8) -> Option<Vec<Vec<RawPoint>>> {
        if depth > 8 {
            return None;
        }
        let (start, end) = self.glyph_data(gid)?;
        if end <= start {
            return Some(Vec::new());
        }
        let contour_count = i16_at(&self.data, start).ok()?;
        if contour_count >= 0 {
            let contour_count = contour_count as usize;
            let mut pos = start + 10;
            let mut end_points = Vec::with_capacity(contour_count);
            for _ in 0..contour_count {
                end_points.push(u16_at(&self.data, pos).ok()? as usize);
                pos += 2;
            }
            let instructions = u16_at(&self.data, pos).ok()? as usize;
            pos += 2 + instructions;
            let point_count = end_points.last().map(|&last| last + 1).unwrap_or(0);
            let mut flags = Vec::with_capacity(point_count);
            while flags.len() < point_count {
                let flag = *self.data.get(pos)?;
                pos += 1;
                flags.push(flag);
                if flag & 0x08 != 0 {
                    let repeat = *self.data.get(pos)?;
                    pos += 1;
                    for _ in 0..repeat {
                        if flags.len() < point_count {
                            flags.push(flag);
                        }
                    }
                }
            }
            let mut xs = Vec::with_capacity(point_count);
            let mut x = 0i32;
            for &flag in &flags {
                let dx = if flag & 0x02 != 0 {
                    let value = *self.data.get(pos)? as i32;
                    pos += 1;
                    if flag & 0x10 != 0 {
                        value
                    } else {
                        -value
                    }
                } else if flag & 0x10 != 0 {
                    0
                } else {
                    let value = i16_at(&self.data, pos).ok()? as i32;
                    pos += 2;
                    value
                };
                x += dx;
                xs.push(x);
            }
            let mut ys = Vec::with_capacity(point_count);
            let mut y = 0i32;
            for &flag in &flags {
                let dy = if flag & 0x04 != 0 {
                    let value = *self.data.get(pos)? as i32;
                    pos += 1;
                    if flag & 0x20 != 0 {
                        value
                    } else {
                        -value
                    }
                } else if flag & 0x20 != 0 {
                    0
                } else {
                    let value = i16_at(&self.data, pos).ok()? as i32;
                    pos += 2;
                    value
                };
                y += dy;
                ys.push(y);
            }
            let mut contours = Vec::with_capacity(contour_count);
            let mut first = 0usize;
            for &last in &end_points {
                if last < first || last >= point_count {
                    first = last + 1;
                    continue;
                }
                let mut contour = Vec::with_capacity(last - first + 1);
                for index in first..=last {
                    contour.push(RawPoint {
                        x: xs[index] as f32,
                        y: ys[index] as f32,
                        on: flags[index] & 0x01 != 0,
                    });
                }
                contours.push(contour);
                first = last + 1;
            }
            return Some(contours);
        }
        // Composite glyph: apply each component's affine transform and offset.
        let mut pos = start + 10;
        let mut contours = Vec::new();
        loop {
            let flags = u16_at(&self.data, pos).ok()?;
            pos += 2;
            let component = u16_at(&self.data, pos).ok()?;
            pos += 2;
            let (dx, dy) = if flags & 0x0001 != 0 {
                if flags & 0x0002 != 0 {
                    let a = i16_at(&self.data, pos).ok()?;
                    let b = i16_at(&self.data, pos + 2).ok()?;
                    pos += 4;
                    (a as f32, b as f32)
                } else {
                    pos += 4;
                    (0.0, 0.0)
                }
            } else if flags & 0x0002 != 0 {
                let a = *self.data.get(pos)? as i8;
                let b = *self.data.get(pos + 1)? as i8;
                pos += 2;
                (a as f32, b as f32)
            } else {
                pos += 2;
                (0.0, 0.0)
            };
            let f2dot14 = |value: i16| value as f32 / 16384.0;
            let (mut sx, mut sy, mut sxy, mut syx) = (1.0f32, 1.0f32, 0.0f32, 0.0f32);
            if flags & 0x0008 != 0 {
                let scale = f2dot14(i16_at(&self.data, pos).ok()?);
                pos += 2;
                sx = scale;
                sy = scale;
            } else if flags & 0x0040 != 0 {
                sx = f2dot14(i16_at(&self.data, pos).ok()?);
                sy = f2dot14(i16_at(&self.data, pos + 2).ok()?);
                pos += 4;
            } else if flags & 0x0080 != 0 {
                sx = f2dot14(i16_at(&self.data, pos).ok()?);
                syx = f2dot14(i16_at(&self.data, pos + 2).ok()?);
                sxy = f2dot14(i16_at(&self.data, pos + 4).ok()?);
                sy = f2dot14(i16_at(&self.data, pos + 6).ok()?);
                pos += 8;
            }
            if let Some(sub) = self.raw_outline(component, depth + 1) {
                for contour in sub {
                    let transformed = contour
                        .into_iter()
                        .map(|point| RawPoint {
                            x: sx * point.x + sxy * point.y + dx,
                            y: syx * point.x + sy * point.y + dy,
                            on: point.on,
                        })
                        .collect();
                    contours.push(transformed);
                }
            }
            if flags & 0x0020 == 0 {
                break;
            }
        }
        Some(contours)
    }
}

/// Parse the horizontal format-0 subtables of a version-0 `kern` table into
/// a sorted pair list (glyph left, glyph right, adjustment in font units).
fn parse_kern(data: &[u8], offset: usize, length: usize) -> Vec<(u16, u16, i16)> {
    let mut pairs = Vec::new();
    let end = offset.saturating_add(length).min(data.len());
    if u16_at(data, offset).unwrap_or(0) != 0 {
        return pairs;
    }
    let tables = u16_at(data, offset + 2).unwrap_or(0) as usize;
    let mut pos = offset + 4;
    for _ in 0..tables {
        if pos + 6 > end {
            break;
        }
        let sub_length = u16_at(data, pos + 2).unwrap_or(0) as usize;
        let coverage = u16_at(data, pos + 4).unwrap_or(0);
        let format = coverage >> 8;
        let horizontal = coverage & 0x0001 != 0;
        if horizontal && format == 0 && pos + 14 <= end {
            let count = u16_at(data, pos + 6).unwrap_or(0) as usize;
            let pairs_start = pos + 14;
            for index in 0..count {
                let entry = pairs_start + index * 6;
                if entry + 6 > end {
                    break;
                }
                let left = u16_at(data, entry).unwrap_or(0);
                let right = u16_at(data, entry + 2).unwrap_or(0);
                let value = i16_at(data, entry + 4).unwrap_or(0);
                pairs.push((left, right, value));
            }
        }
        pos = if sub_length >= 6 {
            pos + sub_length
        } else {
            pos + 6
        };
    }
    pairs.sort_unstable_by_key(|&(left, right, _)| (left, right));
    pairs
}

fn choose_cmap(data: &[u8], cmap_dir: usize) -> Result<CmapTable, FontError> {
    let count = u16_at(data, cmap_dir + 2)? as usize;
    let mut best: Option<(u32, CmapTable)> = None;
    for index in 0..count {
        let rec = cmap_dir + 4 + index * 8;
        let platform = u16_at(data, rec)?;
        let encoding = u16_at(data, rec + 2)?;
        let sub = cmap_dir.checked_add(u32_at(data, rec + 4)? as usize);
        let Some(sub) = sub else { continue };
        let format = match u16_at(data, sub) {
            Ok(format) => format,
            Err(_) => continue,
        };
        let score = match (format, platform, encoding) {
            (12, 3, 10) => 100,
            (12, 0, _) => 90,
            (4, 3, 1) => 80,
            (4, 0, _) => 70,
            (12, _, _) => 60,
            (4, _, _) => 50,
            _ => continue,
        };
        if score > best.as_ref().map(|(score, _)| *score).unwrap_or(0) {
            best = Some((score, CmapTable { offset: sub, format }));
        }
    }
    best.map(|(_, table)| table)
        .ok_or_else(|| err("font cmap has no Unicode format 4 or 12 subtable"))
}

fn format4_lookup(data: &[u8], offset: usize, code: u16) -> Option<u16> {
    let seg_x2 = u16_at(data, offset + 6).ok()? as usize;
    let seg_count = seg_x2 / 2;
    if seg_count == 0 || seg_count > 0x8000 {
        return None;
    }
    let end_codes = offset + 14;
    let start_codes = end_codes + seg_x2 + 2;
    let id_deltas = start_codes + seg_x2;
    let id_range_offsets = id_deltas + seg_x2;
    for index in 0..seg_count {
        let end = u16_at(data, end_codes + index * 2).ok()?;
        if code > end {
            continue;
        }
        let start = u16_at(data, start_codes + index * 2).ok()?;
        if code < start {
            return None;
        }
        let delta = u16_at(data, id_deltas + index * 2).ok()?;
        let range_pos = id_range_offsets + index * 2;
        let range_offset = u16_at(data, range_pos).ok()? as usize;
        if range_offset == 0 {
            let glyph = code.wrapping_add(delta);
            return if glyph == 0 { None } else { Some(glyph) };
        }
        let glyph_pos = range_pos + range_offset + (code - start) as usize * 2;
        let glyph = u16_at(data, glyph_pos).ok()?;
        if glyph == 0 {
            return None;
        }
        let glyph = glyph.wrapping_add(delta);
        return if glyph == 0 { None } else { Some(glyph) };
    }
    None
}

fn format12_lookup(data: &[u8], offset: usize, code: u32) -> Option<u16> {
    let groups = u32_at(data, offset + 12).ok()? as usize;
    let mut low = 0usize;
    let mut high = groups;
    while low < high {
        let mid = (low + high) / 2;
        let group = offset + 16 + mid * 12;
        let start = u32_at(data, group).ok()?;
        let end = u32_at(data, group + 4).ok()?;
        if code < start {
            high = mid;
        } else if code > end {
            low = mid + 1;
        } else {
            let glyph = u32_at(data, group + 8).ok()?.checked_add(code - start)?;
            return if glyph == 0 || glyph > 0xFFFF {
                None
            } else {
                Some(glyph as u16)
            };
        }
    }
    None
}

fn push_line(polygon: &mut Vec<(f32, f32)>, current: &mut (f32, f32), to: (f32, f32)) {
    if (to.0 - current.0).abs() > 1e-6 || (to.1 - current.1).abs() > 1e-6 {
        polygon.push(to);
    }
    *current = to;
}

fn push_quad(
    polygon: &mut Vec<(f32, f32)>,
    current: &mut (f32, f32),
    control: (f32, f32),
    to: (f32, f32),
) {
    let from = *current;
    const STEPS: usize = 8;
    for step in 1..=STEPS {
        let t = step as f32 / STEPS as f32;
        let mt = 1.0 - t;
        let x = mt * mt * from.0 + 2.0 * mt * t * control.0 + t * t * to.0;
        let y = mt * mt * from.1 + 2.0 * mt * t * control.1 + t * t * to.1;
        polygon.push((x, y));
    }
    *current = to;
}

/// Flatten TrueType quadratic contours into pixel-space line polygons (with
/// the y axis flipped so positive pixel y points down).
fn flatten_contours(contours: &[Vec<RawPoint>], scale: f32) -> Vec<Vec<(f32, f32)>> {
    let mut polygons = Vec::new();
    let to_pixel = |point: &RawPoint| (point.x * scale, -point.y * scale);
    for contour in contours {
        let count = contour.len();
        if count == 0 {
            continue;
        }
        let (start_raw, start_index, steps) = match contour.iter().position(|point| point.on) {
            Some(index) => (contour[index], (index + 1) % count, count - 1),
            None => {
                let last = contour[count - 1];
                let first = contour[0];
                (
                    RawPoint {
                        x: (last.x + first.x) * 0.5,
                        y: (last.y + first.y) * 0.5,
                        on: true,
                    },
                    0,
                    count,
                )
            }
        };
        let start = to_pixel(&start_raw);
        let mut polygon: Vec<(f32, f32)> = vec![start];
        let mut current = start;
        let mut control: Option<(f32, f32)> = None;
        for step in 0..steps {
            let raw = contour[(start_index + step) % count];
            let point = to_pixel(&raw);
            match (control.take(), raw.on) {
                (None, true) => push_line(&mut polygon, &mut current, point),
                (None, false) => control = Some(point),
                (Some(control_point), true) => {
                    push_quad(&mut polygon, &mut current, control_point, point)
                }
                (Some(control_point), false) => {
                    let midpoint = (
                        (control_point.0 + point.0) * 0.5,
                        (control_point.1 + point.1) * 0.5,
                    );
                    push_quad(&mut polygon, &mut current, control_point, midpoint);
                    control = Some(point);
                }
            }
        }
        match control {
            Some(control_point) => push_quad(&mut polygon, &mut current, control_point, start),
            None => {
                if (start.0 - current.0).abs() > 1e-6 || (start.1 - current.1).abs() > 1e-6 {
                    polygon.push(start);
                }
            }
        }
        if polygon.len() >= 3 {
            polygons.push(polygon);
        }
    }
    polygons
}

fn winding_nonzero(polygons: &[Vec<(f32, f32)>], x: f32, y: f32) -> bool {
    let mut winding = 0i32;
    for polygon in polygons {
        let count = polygon.len();
        for index in 0..count {
            let (x1, y1) = polygon[index];
            let (x2, y2) = polygon[(index + 1) % count];
            if (y1 <= y && y2 > y) || (y2 <= y && y1 > y) {
                let cross = (x2 - x1) * (y - y1) - (x - x1) * (y2 - y1);
                if y2 > y1 {
                    if cross > 0.0 {
                        winding += 1;
                    }
                } else if cross < 0.0 {
                    winding -= 1;
                }
            }
        }
    }
    winding != 0
}

/// An ordered chain of fonts: the first face that covers a character shapes
/// and rasterizes it, falling back to the next face when needed.
#[derive(Debug, Clone, Default)]
pub struct FontStack {
    fonts: Vec<Arc<Font>>,
}

impl FontStack {
    pub fn new(fonts: Vec<Font>) -> FontStack {
        FontStack {
            fonts: fonts.into_iter().map(Arc::new).collect(),
        }
    }

    pub fn from_arcs(fonts: Vec<Arc<Font>>) -> FontStack {
        FontStack { fonts }
    }

    /// Load an ordered fallback chain from font files.
    pub fn from_paths<P: AsRef<Path>>(paths: &[P]) -> Result<FontStack, FontError> {
        let mut fonts = Vec::with_capacity(paths.len());
        for path in paths {
            fonts.push(Arc::new(Font::load(path)?));
        }
        if fonts.is_empty() {
            return Err(err("font stack needs at least one font"));
        }
        Ok(FontStack { fonts })
    }

    /// Load the house's standard system chain (sans, then broad fallbacks),
    /// returning `None` when the machine has none of the candidate files.
    pub fn system() -> Option<FontStack> {
        let mut fonts = Vec::new();
        for path in system_font_paths() {
            if let Ok(font) = Font::load(&path) {
                fonts.push(Arc::new(font));
            }
        }
        if fonts.is_empty() {
            None
        } else {
            Some(FontStack { fonts })
        }
    }

    /// Load a stack for a CSS `font-family` list: each named family is
    /// resolved against the installed font catalog (with the house aliases
    /// for Arial/Helvetica/Times/Courier/Georgia and the generic families),
    /// then the broad system fallback chain is appended for missing glyphs.
    /// Returns `None` when no named face can be loaded.
    pub fn for_family_list(css: &str) -> Option<FontStack> {
        let mut paths: Vec<String> = Vec::new();
        for raw in css.split(',') {
            let name = raw.trim().trim_matches('"').trim_matches('\'').trim();
            if name.is_empty() {
                continue;
            }
            let lower = name.to_ascii_lowercase();
            if matches!(
                lower.as_str(),
                "inherit" | "initial" | "unset" | "revert" | "revert-layer"
            ) {
                continue;
            }
            for path in resolve_family_paths(name) {
                if !paths.contains(&path) {
                    paths.push(path);
                }
            }
        }
        let mut fonts: Vec<Arc<Font>> = Vec::new();
        for path in &paths {
            if let Ok(font) = Font::load(path) {
                fonts.push(Arc::new(font));
            }
        }
        if fonts.is_empty() {
            return None;
        }
        for path in system_font_paths() {
            if paths.contains(&path) {
                continue;
            }
            if let Ok(font) = Font::load(&path) {
                fonts.push(Arc::new(font));
            }
        }
        Some(FontStack { fonts })
    }

    pub fn font_count(&self) -> usize {
        self.fonts.len()
    }

    pub fn font(&self, index: usize) -> Option<&Font> {
        self.fonts.get(index).map(|font| font.as_ref())
    }

    pub fn primary(&self) -> Option<&Font> {
        self.font(0)
    }

    /// The first face in the chain that covers `ch`, with its glyph id.
    pub fn font_for(&self, ch: char) -> Option<(usize, u16)> {
        for (index, font) in self.fonts.iter().enumerate() {
            if let Some(gid) = font.glyph_index(ch) {
                return Some((index, gid));
            }
        }
        None
    }

    pub fn has_glyph(&self, ch: char) -> bool {
        self.font_for(ch).is_some()
    }

    /// The advance of `ch` in pixels from the first face that covers it,
    /// with a flag when the fallback (not the primary) supplied the glyph.
    pub fn advance_px(&self, ch: char, px_size: i32) -> (i32, bool) {
        if let Some((index, gid)) = self.font_for(ch) {
            (self.fonts[index].glyph_advance_px(gid, px_size), index > 0)
        } else {
            let fallback = self
                .primary()
                .map(|font| font.glyph_advance_px(0, px_size))
                .unwrap_or((px_size.max(1) + 1) / 2);
            (fallback, true)
        }
    }

    /// The `kern` pair adjustment in pixels for two characters, when both
    /// come from the same face of the chain.
    pub fn kerning_px(&self, left: char, right: char, px_size: i32) -> f32 {
        let (Some((left_index, left_gid)), Some((right_index, right_gid))) =
            (self.font_for(left), self.font_for(right))
        else {
            return 0.0;
        };
        if left_index != right_index {
            return 0.0;
        }
        match self.font(left_index) {
            Some(font) => {
                font.kerning_units(left_gid, right_gid) as f32 * px_size.max(1) as f32
                    / font.units_per_em().max(1) as f32
            }
            None => 0.0,
        }
    }

    /// Rasterize `ch` from the first face that covers it.
    pub fn rasterize_char(&self, ch: char, px_size: i32) -> Option<(usize, RasterGlyph)> {
        let (index, gid) = self.font_for(ch)?;
        Some((index, self.fonts[index].rasterize_glyph(gid, px_size)))
    }

    pub fn ascent_px(&self, px_size: i32) -> i32 {
        self.primary()
            .map(|font| font.ascent_px(px_size))
            .unwrap_or(px_size.max(1))
    }

    pub fn descent_px(&self, px_size: i32) -> i32 {
        self.primary()
            .map(|font| font.descent_px(px_size))
            .unwrap_or(0)
    }

    pub fn line_height_px(&self, px_size: i32) -> i32 {
        self.primary()
            .map(|font| font.line_height_px(px_size))
            .unwrap_or(px_size.max(1))
    }
}

/// Replace the six-character subset prefix a PDF-style font name may carry
/// (`ABCDEF+Family`).
fn strip_subset_prefix(name: &str) -> &str {
    let bytes = name.as_bytes();
    if bytes.len() > 7
        && bytes[6] == b'+'
        && bytes[..6].iter().all(|b| b.is_ascii_alphanumeric())
    {
        &name[7..]
    } else {
        name
    }
}

/// Read the font's family name from its `name` table (name ID 16, the
/// typographic family, falling back to ID 1 and then ID 4). Handles Windows
/// UTF-16BE records and Mac Roman ASCII records. Only the table directory and
/// the `name` table are inspected.
fn name_table_family(data: &[u8]) -> Option<String> {
    if data.len() < 12 {
        return None;
    }
    let num_tables = u16_at(data, 4).ok()? as usize;
    let mut name_offset = None;
    for index in 0..num_tables {
        let rec = 12 + index * 16;
        let tag = data.get(rec..rec + 4)?;
        if tag == b"name" {
            name_offset = Some(u32_at(data, rec + 8).ok()? as usize);
            break;
        }
    }
    let offset = name_offset?;
    let count = u16_at(data, offset + 2).ok()? as usize;
    let string_offset = offset.checked_add(u16_at(data, offset + 4).ok()? as usize)?;
    let mut best: Option<(u8, String)> = None;
    for index in 0..count {
        let rec = offset + 6 + index * 12;
        let platform = u16_at(data, rec).ok()?;
        let encoding = u16_at(data, rec + 2).ok()?;
        let name_id = u16_at(data, rec + 6).ok()?;
        let length = u16_at(data, rec + 8).ok()? as usize;
        let string_off = u16_at(data, rec + 10).ok()? as usize;
        if !matches!(name_id, 1 | 4 | 16) {
            continue;
        }
        let start = string_offset.checked_add(string_off)?;
        let bytes = data.get(start..start.checked_add(length)?)?;
        let decoded = if platform == 3 || platform == 0 {
            let units: Vec<u16> = bytes
                .chunks_exact(2)
                .map(|pair| u16::from_be_bytes([pair[0], pair[1]]))
                .collect();
            String::from_utf16_lossy(&units)
        } else if platform == 1 && encoding == 0 {
            bytes.iter().map(|&byte| byte as char).collect()
        } else {
            continue;
        };
        let decoded = decoded.trim().trim_start_matches('\u{feff}');
        if decoded.is_empty() {
            continue;
        }
        let name = strip_subset_prefix(decoded).to_string();
        // Prefer the typographic family (16), then the legacy family (1),
        // then the full name (4); prefer Windows Unicode records over Mac.
        let score = match (name_id, platform) {
            (16, 3) => 0,
            (1, 3) => 1,
            (4, 3) => 2,
            (16, 1) => 3,
            (1, 1) => 4,
            (4, 1) => 5,
            _ => 6,
        };
        if best.as_ref().map_or(true, |(existing, _)| score < *existing) {
            best = Some((score, name));
        }
    }
    best.map(|(_, name)| name)
}

fn normalize_family(name: &str) -> String {
    name.trim()
        .trim_matches('"')
        .trim_matches('\'')
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase()
}

fn font_search_dirs() -> Vec<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    if let Ok(extra) = std::env::var("JAWNOS_FONT_DIRS") {
        for part in extra.split(':').filter(|part| !part.is_empty()) {
            dirs.push(PathBuf::from(part));
        }
    }
    if let Ok(home) = std::env::var("HOME") {
        dirs.push(PathBuf::from(&home).join(".local/share/fonts"));
        dirs.push(PathBuf::from(&home).join(".fonts"));
    }
    if let Ok(data_home) = std::env::var("XDG_DATA_HOME") {
        dirs.push(PathBuf::from(data_home).join("fonts"));
    }
    dirs.push(PathBuf::from("/usr/local/share/fonts"));
    dirs.push(PathBuf::from("/usr/share/fonts"));
    dirs.push(PathBuf::from("/system/fonts"));
    dirs
}

fn collect_font_files(dir: &Path, depth: usize, out: &mut Vec<PathBuf>) {
    if depth > 5 {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            collect_font_files(&path, depth + 1, out);
        } else if let Some(ext) = path.extension().and_then(|ext| ext.to_str()) {
            if ext.eq_ignore_ascii_case("ttf") {
                out.push(path);
            }
        }
    }
}

/// A regular face rather than a bold/italic/oblique/style variant, so the
/// catalog maps a family to the upright book face first.
fn is_regular_face(path: &Path) -> bool {
    let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
        return true;
    };
    let lower = name.to_ascii_lowercase();
    let stem = lower.strip_suffix(".ttf").unwrap_or(&lower);
    !["-bold", "-italic", "-oblique", "-black", "-thin", "-light", "-medium",
      "-semibold", "-heavy", "-extrabold", "-extralight", "-demi", "-book",
      "-semibolditalic", "-bolditalic", "-boldoblique"]
        .iter()
        .any(|token| stem.contains(token))
}

/// Installed font families (lowercase, whitespace-normalized) mapped to the
/// regular `.ttf` path that supplies them. Built once from the font search
/// directories; the parser only reads each file's `name` table metadata.
fn font_catalog() -> &'static HashMap<String, String> {
    static CATALOG: OnceLock<HashMap<String, String>> = OnceLock::new();
    CATALOG.get_or_init(|| {
        let mut files: Vec<PathBuf> = Vec::new();
        for dir in font_search_dirs() {
            collect_font_files(&dir, 0, &mut files);
        }
        files.sort();
        let mut map: HashMap<String, String> = HashMap::new();
        for path in files {
            if !is_regular_face(&path) {
                continue;
            }
            let Ok(data) = fs::read(&path) else {
                continue;
            };
            let Some(family) = name_table_family(&data) else {
                continue;
            };
            let key = normalize_family(&family);
            if key.is_empty() {
                continue;
            }
            map.entry(key)
                .or_insert_with(|| path.to_string_lossy().into_owned());
        }
        map
    })
}

/// The aliases the stock CSS families resolve to when their own face is not
/// installed: metric- or style-compatible house TTFs (Arial/Helvetica to
/// Liberation Sans, Times to Liberation Serif, Courier to Liberation Mono,
/// the Windows families to DejaVu, and the generic families to the house
/// sans/serif/mono faces).
const FAMILY_ALIASES: &[(&str, &[&str])] = &[
    ("arial", &["liberation sans", "dejavu sans"]),
    ("helvetica neue", &["liberation sans", "dejavu sans"]),
    ("helvetica", &["liberation sans", "dejavu sans"]),
    ("times new roman", &["liberation serif", "dejavu serif"]),
    ("times", &["liberation serif", "dejavu serif"]),
    ("courier new", &["liberation mono", "dejavu sans mono"]),
    ("courier", &["liberation mono", "dejavu sans mono"]),
    ("georgia", &["dejavu serif", "liberation serif"]),
    ("palatino linotype", &["dejavu serif", "liberation serif"]),
    ("iowan old style", &["dejavu serif", "liberation serif"]),
    ("palatino", &["dejavu serif", "liberation serif"]),
    ("verdana", &["dejavu sans", "liberation sans"]),
    ("trebuchet ms", &["dejavu sans", "liberation sans"]),
    ("tahoma", &["dejavu sans", "liberation sans"]),
    ("segoe ui", &["dejavu sans", "liberation sans"]),
    ("noto sans", &["dejavu sans", "liberation sans"]),
    ("inter", &["dejavu sans", "liberation sans"]),
    ("cantarell", &["dejavu sans", "liberation sans"]),
    ("impact", &["dejavu sans", "liberation sans"]),
    ("jetbrains mono", &["dejavu sans mono", "liberation mono"]),
    ("comic sans ms", &["dejavu sans", "liberation sans"]),
    ("system-ui", &["dejavu sans", "liberation sans"]),
    ("-apple-system", &["dejavu sans", "liberation sans"]),
    ("ui-sans-serif", &["dejavu sans", "liberation sans"]),
    ("sans-serif", &["dejavu sans", "liberation sans"]),
    ("ui-serif", &["dejavu serif", "liberation serif"]),
    ("serif", &["dejavu serif", "liberation serif"]),
    ("ui-monospace", &["dejavu sans mono", "liberation mono"]),
    ("monospace", &["dejavu sans mono", "liberation mono"]),
    ("cursive", &["dejavu sans", "liberation sans"]),
    ("fantasy", &["dejavu sans", "liberation sans"]),
];

/// Resolve one CSS family name to the installed regular TTF paths that can
/// supply it (the exact family first, then its house aliases). Empty when
/// nothing matches.
pub fn resolve_family_paths(name: &str) -> Vec<String> {
    let key = normalize_family(name);
    if key.is_empty() {
        return Vec::new();
    }
    let catalog = font_catalog();
    let mut paths: Vec<String> = Vec::new();
    if let Some(path) = catalog.get(&key) {
        paths.push(path.clone());
    }
    if let Some((_, aliases)) = FAMILY_ALIASES.iter().find(|(alias, _)| *alias == key) {
        for alias in aliases.iter() {
            if let Some(path) = catalog.get(*alias) {
                if !paths.contains(path) {
                    paths.push(path.clone());
                }
            }
        }
    }
    paths
}

/// Candidate system font files, sans first and the broad fallback faces after
/// it. Only existing files are returned.
pub fn system_font_paths() -> Vec<String> {
    const CANDIDATES: &[&str] = &[
        "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
        "/usr/share/fonts/truetype/noto/NotoSans-Regular.ttf",
        "/usr/share/fonts/truetype/noto/NotoMono-Regular.ttf",
        "/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf",
    ];
    CANDIDATES
        .iter()
        .filter(|path| Path::new(path).is_file())
        .map(|path| path.to_string())
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stack() -> Option<FontStack> {
        FontStack::system()
    }

    #[test]
    fn family_lists_resolve_distinct_installed_faces() {
        let sans = FontStack::for_family_list("Arial, sans-serif");
        let serif = FontStack::for_family_list("Georgia, serif");
        let mono = FontStack::for_family_list("Courier New, monospace");
        let (Some(sans), Some(serif), Some(mono)) = (sans, serif, mono) else {
            return;
        };
        let width = |stack: &FontStack, text: &'static str| -> i32 {
            let px = 28;
            text.chars().map(|ch| stack.advance_px(ch, px).0).sum()
        };
        assert!(sans.font_count() > 0 && serif.font_count() > 0 && mono.font_count() > 0);
        assert_ne!(
            width(&mono, "iiiiiiii"),
            width(&sans, "iiiiiiii"),
            "monospace advances wider than the proportional sans face"
        );
        assert_ne!(
            width(&serif, "Hello, world!"),
            width(&sans, "Hello, world!"),
            "serif and sans resolve to different installed faces"
        );
        // An unknown family falls back to the generic stack rather than panicking.
        let unknown = FontStack::for_family_list("No Such Family, sans-serif");
        assert!(unknown.is_some());
    }

    #[test]
    fn name_table_reads_a_family_name() {
        let Some(path) = system_font_paths().into_iter().next() else {
            return;
        };
        let data = fs::read(&path).unwrap();
        let family = name_table_family(&data).expect("name table family");
        assert!(!family.is_empty());
        assert!(!family.contains('\0'));
    }

    #[test]
    fn cmap_finds_and_misses_glyphs() {
        let Some(stack) = stack() else {
            return;
        };
        let font = stack.primary().unwrap();
        let glyph = font.glyph_index('A').expect("primary has A");
        assert!(glyph > 0);
        assert!(font.advance_units(glyph) > 0);
        assert!(font.advance_px('A', 14).unwrap() > 0);
        assert!(font.glyph_index('\u{10FFFF}').is_none());
    }

    #[test]
    fn hmtx_advances_scale_with_units_per_em() {
        let Some(stack) = stack() else {
            return;
        };
        let font = stack.primary().unwrap();
        let units = font.advance_units_for_char('W').unwrap() as i32;
        let expected = (units * 14 + font.units_per_em() as i32 / 2) / font.units_per_em() as i32;
        assert_eq!(font.advance_px('W', 14), Some(expected));
        assert!(font.advance_px('W', 28).unwrap() > font.advance_px('W', 14).unwrap());
    }

    #[test]
    fn glyf_rasterizes_with_antialiasing() {
        let Some(stack) = stack() else {
            return;
        };
        let font = stack.primary().unwrap();
        let glyph = font.rasterize_char('A', 32).expect("A rasterizes");
        assert!(glyph.width > 0 && glyph.height > 0);
        assert!(glyph.advance > 0);
        assert!(glyph.coverage_sum() > 0);
        assert!(
            glyph.has_partial_coverage(),
            "antialiased edges carry partial coverage"
        );
        assert!(glyph.alpha_at(0, 0) < 255);
        assert_eq!(glyph.alpha.len(), (glyph.width * glyph.height) as usize);
    }

    #[test]
    fn composite_glyphs_paint() {
        let Some(stack) = stack() else {
            return;
        };
        let font = stack.primary().unwrap();
        if font.glyph_index('é').is_some() {
            let glyph = font.rasterize_char('é', 28).expect("é rasterizes");
            assert!(glyph.coverage_sum() > 0, "composite glyph has an outline");
        }
    }

    #[test]
    fn fallback_chain_uses_the_next_face() {
        let Some(stack) = stack() else {
            return;
        };
        let paths = system_font_paths();
        let has_dejavu = paths.iter().any(|path| path.contains("DejaVuSans.ttf"));
        if !has_dejavu || stack.font_count() < 2 {
            return;
        }
        let primary = stack.primary().unwrap();
        assert!(
            primary.glyph_index('⚡').is_none(),
            "Liberation Sans has no U+26A1; the fallback chain must supply it"
        );
        let (index, _) = stack.font_for('⚡').expect("DejaVu Sans falls back for U+26A1");
        assert!(index > 0, "fallback glyph comes from a later face");
        let (advance, fallback) = stack.advance_px('⚡', 14);
        assert!(fallback);
        assert!(advance > 0);
        let glyph = stack.rasterize_char('⚡', 28).expect("fallback glyph rasterizes");
        assert!(glyph.1.coverage_sum() > 0);
        let has_droid = paths.iter().any(|path| path.contains("DroidSansFallbackFull.ttf"));
        if has_droid {
            let (index, _) = stack.font_for('中').expect("Droid Sans Fallback covers CJK");
            assert!(index > 0, "CJK falls through to the Droid face");
        }
    }

    #[test]
    fn kern_table_applies_pair_kerning() {
        let Some(stack) = stack() else {
            return;
        };
        let font = stack.primary().unwrap();
        if font.kern_pairs.is_empty() {
            return;
        }
        let kern = font.kerning_for_chars('A', 'V');
        assert!(kern < 0, "Liberation Sans kerns A/V negatively");
        assert!(stack.kerning_px('A', 'V', 14) < 0.0);
        assert_eq!(stack.kerning_px('A', 'V', 28), stack.kerning_px('A', 'V', 14) * 2.0);
    }

    #[test]
    fn stack_advances_and_rasterizes_spaces_and_unknowns() {
        let Some(stack) = stack() else {
            return;
        };
        let (space, _) = stack.advance_px(' ', 14);
        assert!(space > 0);
        let (unknown, fallback) = stack.advance_px('\u{10FFFF}', 14);
        assert!(fallback);
        assert!(unknown > 0);
        assert!(stack.rasterize_char('\u{10FFFF}', 14).is_none());
        assert!(stack.ascent_px(14) > 0);
        assert!(stack.descent_px(14) < 0);
        assert!(stack.line_height_px(14) > 0);
    }
}
