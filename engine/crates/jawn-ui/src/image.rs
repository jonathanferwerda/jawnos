//! Inline image data for protocol screens.
//!
//! The protocol carries a small image as base64 of raw straight-alpha RGBA
//! pixels (row-major, width * height * 4 bytes) so a Manager screen can hand
//! the engine an icon or avatar without a network fetch. This module keeps the
//! decoder dependency-free and validates the dimensions before the scene gets
//! an image paint.

use crate::pixel::Color;

/// One decoded RGBA image: row-major pixels, `width * height` entries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ImageData {
    pub width: u32,
    pub height: u32,
    pub pixels: Vec<Color>,
}

/// Decode standard base64 (whitespace ignored). Rejects malformed input.
pub fn decode_base64(text: &str) -> Result<Vec<u8>, String> {
    let mut out = Vec::new();
    let mut buffer = 0u32;
    let mut bits = 0u32;
    let mut padding = false;
    for ch in text.chars() {
        if ch.is_whitespace() {
            continue;
        }
        if ch == '=' {
            padding = true;
            continue;
        }
        if padding {
            return Err("base64 has data after its padding".into());
        }
        let value = match ch {
            'A'..='Z' => ch as u32 - 'A' as u32,
            'a'..='z' => ch as u32 - 'a' as u32 + 26,
            '0'..='9' => ch as u32 - '0' as u32 + 52,
            '+' => 62,
            '/' => 63,
            _ => return Err(format!("base64 has an invalid character '{ch}'")),
        };
        buffer = (buffer << 6) | value;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push((buffer >> bits) as u8);
            buffer &= (1 << bits) - 1;
        }
    }
    if bits >= 6 {
        return Err("base64 has a trailing partial group".into());
    }
    Ok(out)
}

/// Decode a base64 RGBA payload into an image of the named dimensions.
///
/// The byte count must be exactly `width * height * 4`.
pub fn decode_rgba_base64(
    text: &str,
    width: i32,
    height: i32,
) -> Result<ImageData, String> {
    if width <= 0 || height <= 0 {
        return Err("image width and height must be positive".into());
    }
    let width = width as u32;
    let height = height as u32;
    let bytes = decode_base64(text)?;
    let expected = width as usize * height as usize * 4;
    if bytes.len() != expected {
        return Err(format!(
            "image has {} byte(s), expected {} for {}x{} RGBA",
            bytes.len(),
            expected,
            width,
            height
        ));
    }
    let mut pixels = Vec::with_capacity(width as usize * height as usize);
    for chunk in bytes.chunks_exact(4) {
        pixels.push(Color::rgba(chunk[0], chunk[1], chunk[2], chunk[3]));
    }
    Ok(ImageData {
        width,
        height,
        pixels,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_decodes_padded_and_ignores_whitespace() {
        assert_eq!(decode_base64("aGVsbG8=").unwrap(), b"hello");
        assert_eq!(decode_base64("aGVs\nbG8=").unwrap(), b"hello");
        assert_eq!(decode_base64("").unwrap(), Vec::<u8>::new());
        assert!(decode_base64("!!!").is_err());
        assert!(decode_base64("aGVsbG8=x").is_err());
        assert!(decode_base64("a").is_err());
    }

    #[test]
    fn rgba_base64_decodes_two_by_two() {
        // Four opaque pixels: red, green, blue, white.
        let bytes: Vec<u8> = vec![
            255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255,
        ];
        let text = base64_encode(&bytes);
        let image = decode_rgba_base64(&text, 2, 2).unwrap();
        assert_eq!((image.width, image.height), (2, 2));
        assert_eq!(image.pixels[0], Color::RED);
        assert_eq!(image.pixels[1], Color::rgba(0, 255, 0, 255));
        assert_eq!(image.pixels[2], Color::rgba(0, 0, 255, 255));
        assert_eq!(image.pixels[3], Color::WHITE);
        assert!(decode_rgba_base64(&text, 3, 2).is_err());
        assert!(decode_rgba_base64(&text, 0, 2).is_err());
    }

    fn base64_encode(bytes: &[u8]) -> String {
        const TABLE: &[u8; 64] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut out = String::new();
        for chunk in bytes.chunks(3) {
            let b0 = chunk[0] as u32;
            let b1 = *chunk.get(1).unwrap_or(&0) as u32;
            let b2 = *chunk.get(2).unwrap_or(&0) as u32;
            let triple = (b0 << 16) | (b1 << 8) | b2;
            out.push(TABLE[((triple >> 18) & 0x3f) as usize] as char);
            out.push(TABLE[((triple >> 12) & 0x3f) as usize] as char);
            if chunk.len() > 1 {
                out.push(TABLE[((triple >> 6) & 0x3f) as usize] as char);
            } else {
                out.push('=');
            }
            if chunk.len() > 2 {
                out.push(TABLE[(triple & 0x3f) as usize] as char);
            } else {
                out.push('=');
            }
        }
        out
    }
}
