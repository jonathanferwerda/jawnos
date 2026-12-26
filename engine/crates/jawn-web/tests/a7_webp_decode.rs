//! A7 WebP lossless decode vectors from real libwebp files.
//!
//! The fixtures under `tests/fixtures/webp/` were written by ImageMagick's
//! lossless WebP encoder (`-define webp:lossless=true`), and each `.rgba` file
//! is the same image decoded back by libwebp as raw 8-bit RGBA. The tests
//! decode the `.webp` bytes with jawn-web's dependency-free decoder and compare
//! every pixel against that reference, covering predictor, cross-colour,
//! subtract-green and colour-indexing transforms, LZ77 copies, the colour
//! cache and meta Huffman groups the encoder chose for these files.

use jawn_web::{decode_image, ImageFormat};

fn check(name: &str, width: u32, height: u32) {
    let webp = match name {
        "alpha6" => include_bytes!("fixtures/webp/alpha6.webp").as_slice(),
        "grad8" => include_bytes!("fixtures/webp/grad8.webp").as_slice(),
        "palette8" => include_bytes!("fixtures/webp/palette8.webp").as_slice(),
        "plasma48" => include_bytes!("fixtures/webp/plasma48.webp").as_slice(),
        "shape32" => include_bytes!("fixtures/webp/shape32.webp").as_slice(),
        "lossy_solid16" => include_bytes!("fixtures/webp/lossy_solid16.webp").as_slice(),
        "lossy_split16" => include_bytes!("fixtures/webp/lossy_split16.webp").as_slice(),
        "lossy_shape32" => include_bytes!("fixtures/webp/lossy_shape32.webp").as_slice(),
        other => panic!("unknown fixture {other}"),
    };
    let expected = match name {
        "alpha6" => include_bytes!("fixtures/webp/alpha6.rgba").as_slice(),
        "grad8" => include_bytes!("fixtures/webp/grad8.rgba").as_slice(),
        "palette8" => include_bytes!("fixtures/webp/palette8.rgba").as_slice(),
        "plasma48" => include_bytes!("fixtures/webp/plasma48.rgba").as_slice(),
        "shape32" => include_bytes!("fixtures/webp/shape32.rgba").as_slice(),
        "lossy_solid16" => include_bytes!("fixtures/webp/lossy_solid16.rgba").as_slice(),
        "lossy_split16" => include_bytes!("fixtures/webp/lossy_split16.rgba").as_slice(),
        "lossy_shape32" => include_bytes!("fixtures/webp/lossy_shape32.rgba").as_slice(),
        other => panic!("unknown fixture {other}"),
    };
    assert_eq!(ImageFormat::detect(webp), Some(ImageFormat::WebP));
    let image = decode_image(webp, None).unwrap_or_else(|error| panic!("{name}: {error}"));
    assert_eq!((image.width, image.height), (width, height), "{name} size");
    assert_eq!(image.pixels.len() * 4, expected.len(), "{name} pixel count");
    for (index, pixel) in image.pixels.iter().enumerate() {
        let at = index * 4;
        let want = [
            expected[at],
            expected[at + 1],
            expected[at + 2],
            expected[at + 3],
        ];
        let got = [pixel.r, pixel.g, pixel.b, pixel.a];
        assert_eq!(got, want, "{name} pixel {index}");
    }
}

#[test]
fn lossless_predictor_gradient_matches_libwebp() {
    check("grad8", 8, 8);
}

#[test]
fn lossless_palette_indexing_matches_libwebp() {
    check("palette8", 8, 8);
}

#[test]
fn lossless_alpha_image_matches_libwebp() {
    check("alpha6", 6, 4);
}

#[test]
fn lossless_shape_and_fractal_match_libwebp() {
    check("shape32", 32, 32);
    check("plasma48", 48, 48);
}

#[test]
fn lossy_vp8_solid_split_and_shape_match_libwebp() {
    check("lossy_solid16", 16, 16);
    check("lossy_split16", 16, 16);
    check("lossy_shape32", 32, 32);
}
