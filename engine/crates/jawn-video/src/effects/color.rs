//! Colour and tone pedals: lift/gamma/gain grading, duotone and 3D LUT looks.

use std::fmt;

use crate::{rec709_luma, Effect, Frame, BYTES_PER_PIXEL};

/// Lift/gamma/gain grading with temperature and tint, baked into a per-channel
/// 256-entry lookup table when the pedal is built.
///
/// Each control is clamped to `-100..=100` in [`LiftGammaGain::new`]. With every
/// control at zero the table is an exact identity: lift leaves `v` alone, gain
/// multiplies by `1`, gamma raises `v` to the power `1`, and the temperature and
/// tint offsets are zero.
///
/// The table is built left to right, exactly as documented: lift the shadows,
/// apply gain, apply gamma, then shift red and blue by temperature and green by
/// tint. `apply` only reads and writes the visible pixels and leaves alpha (and
/// all row padding) untouched.
#[derive(Clone, Debug, PartialEq)]
pub struct LiftGammaGain {
    lift: i16,
    gamma: i16,
    gain: i16,
    temperature: i16,
    tint: i16,
    lut: [[u8; 3]; 256],
}

impl LiftGammaGain {
    /// Build the pedal, clamping each control to `-100..=100`.
    pub fn new(lift: i16, gamma: i16, gain: i16, temperature: i16, tint: i16) -> Self {
        let lift = lift.clamp(-100, 100);
        let gamma = gamma.clamp(-100, 100);
        let gain = gain.clamp(-100, 100);
        let temperature = temperature.clamp(-100, 100);
        let tint = tint.clamp(-100, 100);

        let lift_scale = f32::from(lift) / 100.0;
        let gamma_scale = f32::from(gamma) / 100.0;
        let gain_scale = f32::from(gain) / 100.0;
        let temperature_scale = f32::from(temperature) / 100.0 * 0.15;
        let tint_scale = f32::from(tint) / 100.0 * 0.15;

        let mut lut = [[0u8; 3]; 256];
        for (value, entry) in lut.iter_mut().enumerate() {
            let v = value as f32 / 255.0;
            for (channel, slot) in entry.iter_mut().enumerate() {
                let mut x = v;
                // Lift the shadows, leaving white fixed.
                x += lift_scale * 0.25 * (1.0 - x);
                // Gain: scale the whole range.
                x *= 1.0 + gain_scale;
                // Gamma: `gamma > 0` brightens the mids. Clamp the base at zero
                // so a negative lift multiplied by a fractional power is not NaN.
                x = x.max(0.0).powf(1.0 / (1.0 + gamma_scale));
                // Temperature shifts red and blue; tint shifts green.
                match channel {
                    0 => x += temperature_scale,
                    1 => x += tint_scale,
                    2 => x -= temperature_scale,
                    _ => {}
                }
                *slot = (x.clamp(0.0, 1.0) * 255.0).round() as u8;
            }
        }

        Self {
            lift,
            gamma,
            gain,
            temperature,
            tint,
            lut,
        }
    }

    /// The clamped lift control.
    pub fn lift(&self) -> i16 {
        self.lift
    }

    /// The clamped gamma control.
    pub fn gamma(&self) -> i16 {
        self.gamma
    }

    /// The clamped gain control.
    pub fn gain(&self) -> i16 {
        self.gain
    }

    /// The clamped temperature control.
    pub fn temperature(&self) -> i16 {
        self.temperature
    }

    /// The clamped tint control.
    pub fn tint(&self) -> i16 {
        self.tint
    }
}

impl Effect for LiftGammaGain {
    fn name(&self) -> &'static str {
        "lift_gamma_gain"
    }

    fn apply(&self, frame: &mut Frame) {
        for y in 0..frame.height() {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                pixel[0] = self.lut[pixel[0] as usize][0];
                pixel[1] = self.lut[pixel[1] as usize][1];
                pixel[2] = self.lut[pixel[2] as usize][2];
            }
        }
    }
}

/// Map the picture along a two-colour ramp: shadows become `shadow`, highlights
/// become `highlight`, and `mix`/100 blends the original toward that ramp.
///
/// `mix` is clamped to `0..=100` when the pedal is built. `0` is the identity
/// (the effect returns without touching the frame) and `100` replaces each pixel
/// with the ramp colour. Alpha is preserved.
#[derive(Clone, Debug, PartialEq)]
pub struct Duotone {
    shadow: [u8; 3],
    highlight: [u8; 3],
    mix: u8,
}

impl Duotone {
    /// Build the pedal with two colours and a blend percentage.
    pub fn new(shadow: [u8; 3], highlight: [u8; 3], mix: u8) -> Self {
        Self {
            shadow,
            highlight,
            mix: mix.min(100),
        }
    }

    /// The shadow colour (`Y = 0`).
    pub fn shadow(&self) -> [u8; 3] {
        self.shadow
    }

    /// The highlight colour (`Y = 255`).
    pub fn highlight(&self) -> [u8; 3] {
        self.highlight
    }

    /// The clamped blend percentage.
    pub fn mix(&self) -> u8 {
        self.mix
    }
}

impl Effect for Duotone {
    fn name(&self) -> &'static str {
        "duotone"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.mix == 0 {
            return;
        }
        let mix = i32::from(self.mix);
        for y in 0..frame.height() {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                let luma = i32::from(rec709_luma(pixel[0], pixel[1], pixel[2]));
                for channel in 0..3 {
                    let shadow = i32::from(self.shadow[channel]);
                    let highlight = i32::from(self.highlight[channel]);
                    let ramp = shadow + (highlight - shadow) * luma / 255;
                    let original = i32::from(pixel[channel]);
                    pixel[channel] = (original + (ramp - original) * mix / 100).clamp(0, 255) as u8;
                }
            }
        }
    }
}

/// A 3D colour lookup table applied with trilinear interpolation.
///
/// Build one from a built-in preset ([`Lut3d::preset`]), an Adobe `.cube`
/// ([`Lut3d::from_cube`]), an Autodesk `.3dl` ([`Lut3d::from_3dl`]) or a path
/// ([`Lut3d::from_path`]). Reading a file happens once, on the control thread.
///
/// `amount` is clamped to `0..=100`; `0` is the identity and `100` replaces the
/// pixel with the table's output. Alpha is preserved.
#[derive(Clone, Debug, PartialEq)]
pub struct Lut3d {
    size: usize,
    data: Vec<[f32; 3]>,
    domain_min: [f32; 3],
    domain_max: [f32; 3],
    amount: u8,
}

/// Why a LUT could not be built.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LutError {
    /// The `.cube` text never declared `LUT_3D_SIZE`.
    MissingSize,
    /// The declared or inferred size is outside `2..=65`.
    InvalidSize(usize),
    /// The file contained no colour triples.
    MissingData,
    /// The number of triples does not match the declared size cubed.
    WrongDataCount { expected: usize, found: usize },
    /// A non-comment line could not be parsed.
    InvalidLine { line: usize, text: String },
    /// `DOMAIN_MAX` is not strictly greater than `DOMAIN_MIN`.
    InvalidDomain,
    /// The file extension is neither `.cube` nor `.3dl`.
    UnsupportedExtension(String),
    /// Reading the file failed.
    Io(String),
}

impl fmt::Display for LutError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            LutError::MissingSize => write!(f, "LUT is missing its LUT_3D_SIZE declaration"),
            LutError::InvalidSize(size) => {
                write!(f, "LUT size {size} is out of range (expected 2..=65)")
            }
            LutError::MissingData => write!(f, "LUT has no colour data"),
            LutError::WrongDataCount { expected, found } => {
                write!(f, "LUT expects {expected} triples but found {found}")
            }
            LutError::InvalidLine { line, text } => {
                write!(f, "LUT line {line} could not be parsed: {text:?}")
            }
            LutError::InvalidDomain => write!(f, "LUT DOMAIN_MAX must exceed DOMAIN_MIN"),
            LutError::UnsupportedExtension(extension) => {
                write!(
                    f,
                    "unsupported LUT extension {extension:?} (expected .cube or .3dl)"
                )
            }
            LutError::Io(message) => write!(f, "could not read LUT: {message}"),
        }
    }
}

impl std::error::Error for LutError {}

impl Lut3d {
    /// Build one of the built-in looks. Preset `0` (or any unknown preset) is an
    /// exact identity cube; `1` is teal and orange, `2` bleach bypass, `3` warm
    /// film and `4` cool film. `amount` is clamped to `0..=100`.
    pub fn preset(preset: u8, amount: u8) -> Self {
        let amount = amount.min(100);
        match preset {
            1 | 2 | 3 | 4 => {
                let size = 17usize;
                let denominator = (size - 1) as f32;
                let mut data = Vec::with_capacity(size * size * size);
                for blue in 0..size {
                    let b = blue as f32 / denominator;
                    for green in 0..size {
                        let g = green as f32 / denominator;
                        for red in 0..size {
                            let r = red as f32 / denominator;
                            data.push(look(preset, r, g, b));
                        }
                    }
                }
                Self::from_parts(size, data, amount, [0.0; 3], [1.0; 3])
            }
            _ => {
                // A 2-point cube whose corners are the identity.
                let size = 2usize;
                let denominator = (size - 1) as f32;
                let mut data = Vec::with_capacity(size * size * size);
                for blue in 0..size {
                    let b = blue as f32 / denominator;
                    for green in 0..size {
                        let g = green as f32 / denominator;
                        for red in 0..size {
                            let r = red as f32 / denominator;
                            data.push([r, g, b]);
                        }
                    }
                }
                Self::from_parts(size, data, amount, [0.0; 3], [1.0; 3])
            }
        }
    }

    /// Parse Adobe `.cube` text. Keywords are matched case-insensitively.
    ///
    /// Data lines hold three floats and are read with the red index varying
    /// fastest, then green, then blue (`index = r + g*N + b*N*N`). The number of
    /// triples must be exactly `N*N*N`. `amount` is clamped to `0..=100`.
    pub fn from_cube(text: &str, amount: u8) -> Result<Self, LutError> {
        let mut size: Option<usize> = None;
        let mut domain_min = [0.0f32; 3];
        let mut domain_max = [1.0f32; 3];
        let mut data: Vec<[f32; 3]> = Vec::new();

        for (offset, raw) in text.lines().enumerate() {
            let line_number = offset + 1;
            let line = raw.trim();
            if line.is_empty() || line.starts_with('#') {
                continue;
            }
            let mut tokens = line.split_whitespace();
            let first = tokens.next().expect("a non-empty line has a token");
            match first.to_ascii_uppercase().as_str() {
                "TITLE" => {}
                "LUT_3D_SIZE" => {
                    let token = tokens.next().ok_or(LutError::InvalidLine {
                        line: line_number,
                        text: line.to_string(),
                    })?;
                    let declared = token.parse::<usize>().map_err(|_| LutError::InvalidLine {
                        line: line_number,
                        text: line.to_string(),
                    })?;
                    if !(2..=65).contains(&declared) {
                        return Err(LutError::InvalidSize(declared));
                    }
                    size = Some(declared);
                }
                "DOMAIN_MIN" => {
                    domain_min = parse_triple(tokens, line_number, line)?;
                }
                "DOMAIN_MAX" => {
                    domain_max = parse_triple(tokens, line_number, line)?;
                }
                "LUT_1D_SIZE" => {
                    return Err(LutError::InvalidLine {
                        line: line_number,
                        text: "1D LUTs are not supported".to_string(),
                    });
                }
                _ => {
                    let r = first.parse::<f32>().map_err(|_| LutError::InvalidLine {
                        line: line_number,
                        text: line.to_string(),
                    })?;
                    let g = tokens
                        .next()
                        .ok_or(LutError::InvalidLine {
                            line: line_number,
                            text: line.to_string(),
                        })?
                        .parse::<f32>()
                        .map_err(|_| LutError::InvalidLine {
                            line: line_number,
                            text: line.to_string(),
                        })?;
                    let b = tokens
                        .next()
                        .ok_or(LutError::InvalidLine {
                            line: line_number,
                            text: line.to_string(),
                        })?
                        .parse::<f32>()
                        .map_err(|_| LutError::InvalidLine {
                            line: line_number,
                            text: line.to_string(),
                        })?;
                    data.push([r, g, b]);
                }
            }
        }

        let size = size.ok_or(LutError::MissingSize)?;
        if data.is_empty() {
            return Err(LutError::MissingData);
        }
        let expected = size * size * size;
        if data.len() != expected {
            return Err(LutError::WrongDataCount {
                expected,
                found: data.len(),
            });
        }
        if (0..3).any(|channel| !(domain_max[channel] > domain_min[channel])) {
            return Err(LutError::InvalidDomain);
        }
        Ok(Self::from_parts(size, data, amount, domain_min, domain_max))
    }

    /// Parse Autodesk `.3dl` text.
    ///
    /// An optional `3DMESH` line and an optional size line (`N` or `N N N`) are
    /// skipped. The remaining integer triples are flattened; their count is
    /// `N^3` and `N` is inferred from the cube root. Values in `0..=4095` scale
    /// to `0..=1`. `amount` is clamped to `0..=100`.
    pub fn from_3dl(text: &str, amount: u8) -> Result<Self, LutError> {
        let lines: Vec<(&str, usize)> = text
            .lines()
            .enumerate()
            .map(|(offset, raw)| (raw.trim(), offset + 1))
            .filter(|(line, _)| !line.is_empty() && !line.starts_with('#'))
            .collect();

        let mut start = 0;
        if start < lines.len() && lines[start].0.eq_ignore_ascii_case("3DMESH") {
            start += 1;
        }
        if start < lines.len() && lines[start].0.to_ascii_lowercase().starts_with("mesh") {
            start += 1;
        }
        // A lone integer or an equal triple before the data is a size header —
        // but only accept it when the remaining triples actually match N^3, so a
        // `0 0 0` black data line is never mistaken for one.
        if start < lines.len() {
            let (line, _) = lines[start];
            let numbers: Option<Vec<i64>> = line
                .split_whitespace()
                .map(|token| token.parse().ok())
                .collect();
            if let Some(numbers) = numbers {
                let header = match numbers.as_slice() {
                    [only] => Some(*only),
                    [red, green, blue] if red == green && green == blue => Some(*red),
                    _ => None,
                };
                if let Some(declared) = header {
                    if (2..=65).contains(&declared) {
                        let remaining = count_integers(&lines[start + 1..]);
                        if remaining % 3 == 0
                            && remaining / 3 == (declared * declared * declared) as usize
                        {
                            start += 1;
                        }
                    }
                }
            }
        }

        let mut values: Vec<i64> = Vec::new();
        for (line, line_number) in &lines[start..] {
            for token in line.split_whitespace() {
                let value = token.parse::<i64>().map_err(|_| LutError::InvalidLine {
                    line: *line_number,
                    text: line.to_string(),
                })?;
                values.push(value);
            }
        }

        if values.is_empty() {
            return Err(LutError::MissingData);
        }
        if values.len() % 3 != 0 {
            return Err(LutError::WrongDataCount {
                expected: values.len() / 3 * 3,
                found: values.len(),
            });
        }
        let count = values.len() / 3;
        let size = (count as f64).cbrt().round() as usize;
        if size < 2 || size > 65 || size * size * size != count {
            return Err(LutError::WrongDataCount {
                expected: size.max(2) * size.max(2) * size.max(2),
                found: count,
            });
        }

        let data = values
            .chunks_exact(3)
            .map(|triple| {
                [
                    (triple[0] as f32 / 4095.0).clamp(0.0, 1.0),
                    (triple[1] as f32 / 4095.0).clamp(0.0, 1.0),
                    (triple[2] as f32 / 4095.0).clamp(0.0, 1.0),
                ]
            })
            .collect();

        Ok(Self::from_parts(size, data, amount, [0.0; 3], [1.0; 3]))
    }

    /// Read a `.cube` or `.3dl` file (extension matched case-insensitively).
    /// The file is read when the worker rebuilds its pipeline, never per frame,
    /// and a file over the size cap is refused rather than read into memory.
    pub fn from_path(path: &std::path::Path, amount: u8) -> Result<Self, LutError> {
        const MAX_LUT_BYTES: u64 = 64 * 1024 * 1024;
        let meta = std::fs::metadata(path).map_err(|error| LutError::Io(error.to_string()))?;
        if meta.len() > MAX_LUT_BYTES {
            return Err(LutError::Io(format!(
                "{} is {} bytes, over the {} byte LUT cap",
                path.display(),
                meta.len(),
                MAX_LUT_BYTES
            )));
        }
        let text =
            std::fs::read_to_string(path).map_err(|error| LutError::Io(error.to_string()))?;
        let extension = path
            .extension()
            .and_then(|value| value.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        match extension.as_str() {
            "cube" => Self::from_cube(&text, amount),
            "3dl" => Self::from_3dl(&text, amount),
            other => Err(LutError::UnsupportedExtension(other.to_string())),
        }
    }

    /// The cube edge length (`N`).
    pub fn size(&self) -> usize {
        self.size
    }

    /// The clamped blend percentage.
    pub fn amount(&self) -> u8 {
        self.amount
    }

    fn from_parts(
        size: usize,
        data: Vec<[f32; 3]>,
        amount: u8,
        domain_min: [f32; 3],
        domain_max: [f32; 3],
    ) -> Self {
        Self {
            size,
            data,
            domain_min,
            domain_max,
            amount: amount.min(100),
        }
    }

    /// Trilinear lookup for one normalised RGB triple.
    fn sample(&self, r: f32, g: f32, b: f32) -> [f32; 3] {
        let size = self.size;
        let max = (size - 1) as f32;
        let axis = |value: f32, low: f32, high: f32| -> f32 {
            let span = high - low;
            if span.abs() < f32::EPSILON {
                0.0
            } else {
                ((value - low) / span).clamp(0.0, 1.0) * max
            }
        };

        let red = axis(r, self.domain_min[0], self.domain_max[0]);
        let green = axis(g, self.domain_min[1], self.domain_max[1]);
        let blue = axis(b, self.domain_min[2], self.domain_max[2]);

        let r0 = red.floor() as usize;
        let g0 = green.floor() as usize;
        let b0 = blue.floor() as usize;
        let r1 = (r0 + 1).min(size - 1);
        let g1 = (g0 + 1).min(size - 1);
        let b1 = (b0 + 1).min(size - 1);
        let fr = red - r0 as f32;
        let fg = green - g0 as f32;
        let fb = blue - b0 as f32;

        let at = |ri: usize, gi: usize, bi: usize, channel: usize| -> f32 {
            self.data[ri + gi * size + bi * size * size][channel]
        };

        let mut out = [0.0f32; 3];
        for (channel, slot) in out.iter_mut().enumerate() {
            let c000 = at(r0, g0, b0, channel);
            let c100 = at(r1, g0, b0, channel);
            let c010 = at(r0, g1, b0, channel);
            let c110 = at(r1, g1, b0, channel);
            let c001 = at(r0, g0, b1, channel);
            let c101 = at(r1, g0, b1, channel);
            let c011 = at(r0, g1, b1, channel);
            let c111 = at(r1, g1, b1, channel);

            let c00 = c000 + (c100 - c000) * fr;
            let c10 = c010 + (c110 - c010) * fr;
            let c01 = c001 + (c101 - c001) * fr;
            let c11 = c011 + (c111 - c011) * fr;
            let c0 = c00 + (c10 - c00) * fg;
            let c1 = c01 + (c11 - c01) * fg;
            *slot = c0 + (c1 - c0) * fb;
        }
        out
    }
}

impl Effect for Lut3d {
    fn name(&self) -> &'static str {
        "lut"
    }

    fn apply(&self, frame: &mut Frame) {
        if self.amount == 0 {
            return;
        }
        let amount = f32::from(self.amount) / 100.0;
        for y in 0..frame.height() {
            for pixel in frame.visible_row_mut(y).chunks_exact_mut(BYTES_PER_PIXEL) {
                let graded = self.sample(
                    f32::from(pixel[0]) / 255.0,
                    f32::from(pixel[1]) / 255.0,
                    f32::from(pixel[2]) / 255.0,
                );
                for channel in 0..3 {
                    let original = f32::from(pixel[channel]) / 255.0;
                    let value = original + (graded[channel] - original) * amount;
                    pixel[channel] = (value.clamp(0.0, 1.0) * 255.0).round() as u8;
                }
            }
        }
    }
}

/// The deterministic grading function behind each preset.
fn look(preset: u8, r: f32, g: f32, b: f32) -> [f32; 3] {
    let base = [r, g, b];
    match preset {
        // Teal in the shadows, orange in the highlights.
        1 => {
            let luma = luma_rgb(r, g, b);
            let teal = [0.05, 0.45, 0.50];
            let orange = [1.0, 0.55, 0.18];
            let mut out = [0.0f32; 3];
            for channel in 0..3 {
                let tint = teal[channel] * (1.0 - luma) + orange[channel] * luma;
                out[channel] = base[channel] * 0.65 + tint * 0.35;
                out[channel] = ((out[channel] - 0.5) * 1.05 + 0.5).clamp(0.0, 1.0);
            }
            out
        }
        // Desaturate toward luma, then push the contrast.
        2 => {
            let luma = luma_rgb(r, g, b);
            let mut out = [0.0f32; 3];
            for channel in 0..3 {
                let desaturated = base[channel] * 0.35 + luma * 0.65;
                out[channel] = ((desaturated - 0.5) * 1.45 + 0.5).clamp(0.0, 1.0);
            }
            out
        }
        // Warm film: lift red, trim blue.
        3 => [
            (base[0] * 1.08 + 0.02).clamp(0.0, 1.0),
            (base[1] * 1.02 + 0.01).clamp(0.0, 1.0),
            (base[2] * 0.90).clamp(0.0, 1.0),
        ],
        // Cool film: trim red, lift blue.
        4 => [
            (base[0] * 0.90).clamp(0.0, 1.0),
            (base[1] * 1.00).clamp(0.0, 1.0),
            (base[2] * 1.08 + 0.02).clamp(0.0, 1.0),
        ],
        _ => base,
    }
}

/// Rec. 709 luma in floating point, for the preset looks.
fn luma_rgb(r: f32, g: f32, b: f32) -> f32 {
    0.2126 * r + 0.7152 * g + 0.0722 * b
}

/// Parse three whitespace-separated floats for `DOMAIN_MIN`/`DOMAIN_MAX`.
fn parse_triple<'a>(
    mut tokens: impl Iterator<Item = &'a str>,
    line_number: usize,
    line: &str,
) -> Result<[f32; 3], LutError> {
    let mut values = [0.0f32; 3];
    for value in &mut values {
        let token = tokens.next().ok_or(LutError::InvalidLine {
            line: line_number,
            text: line.to_string(),
        })?;
        *value = token.parse::<f32>().map_err(|_| LutError::InvalidLine {
            line: line_number,
            text: line.to_string(),
        })?;
    }
    Ok(values)
}

/// Count integer tokens across the remaining `.3dl` lines.
fn count_integers(lines: &[(&str, usize)]) -> usize {
    lines
        .iter()
        .map(|(line, _)| line.split_whitespace().count())
        .sum()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn checkerboard(width: u32, height: u32, pts: i64) -> Frame {
        let mut frame = Frame::new(width, height, pts);
        for y in 0..height {
            for x in 0..width {
                let r = (x * 40) as u8;
                let g = (y * 60) as u8;
                let b = ((x + y) * 20) as u8;
                frame.set_pixel(x, y, [r, g, b, 255]);
            }
        }
        frame
    }

    const IDENTITY_CUBE: &str = "TITLE \"identity\"\n\
        # a comment\n\
        LUT_3D_SIZE 2\n\
        DOMAIN_MIN 0 0 0\n\
        DOMAIN_MAX 1 1 1\n\
        0 0 0\n\
        1 0 0\n\
        0 1 0\n\
        1 1 0\n\
        0 0 1\n\
        1 0 1\n\
        0 1 1\n\
        1 1 1\n";

    const IDENTITY_3DL: &str = "3DMESH\n\
        # inferred size\n\
        2\n\
        0 0 0\n\
        4095 0 0\n\
        0 4095 0\n\
        4095 4095 0\n\
        0 0 4095\n\
        4095 0 4095\n\
        0 4095 4095\n\
        4095 4095 4095\n";

    #[test]
    fn color_effects_preserve_shape_and_pts() {
        let frame = checkerboard(4, 3, 123);
        let effects: Vec<Box<dyn Effect>> = vec![
            Box::new(LiftGammaGain::new(10, 5, -5, 3, -2)),
            Box::new(Duotone::new([10, 20, 30], [200, 210, 220], 60)),
            Box::new(Lut3d::preset(1, 50)),
        ];
        for effect in effects {
            let mut copy = frame.clone();
            effect.apply(&mut copy);
            assert_eq!(copy.width(), 4);
            assert_eq!(copy.height(), 3);
            assert_eq!(copy.stride(), 16);
            assert_eq!(copy.pts(), 123);
        }
    }

    #[test]
    fn lift_gamma_gain_with_zero_controls_is_the_identity() {
        let mut frame = checkerboard(4, 3, 123);
        let before = frame.clone();
        LiftGammaGain::new(0, 0, 0, 0, 0).apply(&mut frame);
        assert_eq!(frame, before);
        assert_eq!(frame.pts(), 123);
    }

    #[test]
    fn lift_gamma_gain_clamps_its_controls() {
        let effect = LiftGammaGain::new(500, -500, 1000, -1000, 42);
        assert_eq!(effect.lift(), 100);
        assert_eq!(effect.gamma(), -100);
        assert_eq!(effect.gain(), 100);
        assert_eq!(effect.temperature(), -100);
        assert_eq!(effect.tint(), 42);
        assert_eq!(effect.name(), "lift_gamma_gain");
    }

    #[test]
    fn duotone_mix_zero_is_the_identity() {
        let mut frame = checkerboard(4, 3, 123);
        let before = frame.clone();
        Duotone::new([10, 20, 30], [200, 210, 220], 0).apply(&mut frame);
        assert_eq!(frame, before);
        assert_eq!(frame.pts(), 123);
    }

    #[test]
    fn duotone_full_mix_maps_black_and_white_to_the_two_colours() {
        let mut frame = Frame::new(2, 1, 123);
        frame.set_pixel(0, 0, [0, 0, 0, 255]);
        frame.set_pixel(1, 0, [255, 255, 255, 128]);
        Duotone::new([10, 20, 30], [200, 210, 220], 100).apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([10, 20, 30, 255]));
        assert_eq!(frame.pixel(1, 0), Some([200, 210, 220, 128]));
        assert_eq!(frame.pts(), 123);
    }

    #[test]
    fn a_cube_identity_maps_black_and_white_to_themselves() {
        let lut = Lut3d::from_cube(IDENTITY_CUBE, 100).expect("the identity cube parses");
        assert_eq!(lut.name(), "lut");
        assert_eq!(lut.size(), 2);
        let mut frame = Frame::new(2, 1, 123);
        frame.set_pixel(0, 0, [0, 0, 0, 255]);
        frame.set_pixel(1, 0, [255, 255, 255, 255]);
        lut.apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([0, 0, 0, 255]));
        assert_eq!(frame.pixel(1, 0), Some([255, 255, 255, 255]));
        assert_eq!(frame.pts(), 123);
    }

    #[test]
    fn a_malformed_cube_is_an_error() {
        // Too few triples for the declared size.
        assert!(Lut3d::from_cube("LUT_3D_SIZE 2\n0 0 0\n", 100).is_err());
        // No size declaration at all.
        assert!(Lut3d::from_cube("0 0 0\n1 1 1\n", 100).is_err());
        // Size out of the accepted range.
        assert!(Lut3d::from_cube("LUT_3D_SIZE 1\n0 0 0\n", 100).is_err());
    }

    #[test]
    fn a_3dl_identity_maps_black_and_white_to_themselves() {
        let lut = Lut3d::from_3dl(IDENTITY_3DL, 100).expect("the identity .3dl parses");
        assert_eq!(lut.size(), 2);
        let mut frame = Frame::new(2, 1, 123);
        frame.set_pixel(0, 0, [0, 0, 0, 255]);
        frame.set_pixel(1, 0, [255, 255, 255, 255]);
        lut.apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([0, 0, 0, 255]));
        assert_eq!(frame.pixel(1, 0), Some([255, 255, 255, 255]));
        assert_eq!(frame.pts(), 123);
    }

    #[test]
    fn preset_zero_is_the_identity() {
        let mut frame = checkerboard(4, 3, 123);
        let before = frame.clone();
        Lut3d::preset(0, 100).apply(&mut frame);
        assert_eq!(frame, before);
        assert_eq!(frame.pts(), 123);
    }
}
