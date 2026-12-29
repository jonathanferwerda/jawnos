//! A pre-rendered overlay composited onto the final frame.
//!
//! The browser draws text, icons and Marker sketches on a canvas; the manager
//! rasterizes that canvas to tightly packed RGBA8 and hands the engine a path
//! (`docs/video-engine.md` §5.2). This module loads that file once, validates
//! its shape and blends it source-over onto a [`Frame`] after geometry,
//! effects and the timeline, so the frame every sink carries already has the
//! overlay burned in.
//!
//! The image is **tightly packed**: exactly `width * height * 4` bytes, red
//! first, alpha last. There is no PNG decoder here; a raw file keeps the
//! default crate build dependency-free.
//!
//! All arithmetic is integer and deterministic: with `a` the overlay alpha
//! scaled by the opacity (`overlay_alpha * opacity` in `0..=25500`),
//! `out = (src * a + dst * (25500 - a) + 12750) / 25500` per colour channel.
//! The frame's own alpha is never changed.

use std::fmt;
use std::fs::File;
use std::io::Read;
use std::path::Path;

use crate::{Frame, BYTES_PER_PIXEL};

/// Largest width or height an overlay image may have.
pub const MAX_OVERLAY_DIMENSION: u32 = 8192;

/// Largest overlay file the engine will read.
pub const MAX_OVERLAY_BYTES: u64 = 64 * 1024 * 1024;

/// `overlay_alpha * opacity` has range `0..=255 * 100`.
const ALPHA_SCALE: u32 = 255 * 100;

/// Half of [`ALPHA_SCALE`], for round-to-nearest in integer division.
const ALPHA_ROUND: u32 = ALPHA_SCALE / 2;

/// Why an overlay image could not be loaded.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OverlayError {
    /// A zero dimension cannot index an image.
    EmptyDimension {
        /// The width it was asked for.
        width: u32,
        /// The height it was asked for.
        height: u32,
    },
    /// A side is above [`MAX_OVERLAY_DIMENSION`].
    DimensionTooLarge {
        /// The width it was asked for.
        width: u32,
        /// The height it was asked for.
        height: u32,
        /// The per-side cap.
        maximum: u32,
    },
    /// `width * height * 4` exceeds [`MAX_OVERLAY_BYTES`] or the address space.
    ImageTooLarge {
        /// The width it was asked for.
        width: u32,
        /// The height it was asked for.
        height: u32,
        /// The byte cap.
        maximum: u64,
    },
    /// The file on disk is above [`MAX_OVERLAY_BYTES`].
    FileTooLarge {
        /// The file's length.
        bytes: u64,
        /// The byte cap.
        maximum: u64,
    },
    /// The file length is not exactly `width * height * 4`.
    LengthMismatch {
        /// The width it was asked for.
        width: u32,
        /// The height it was asked for.
        height: u32,
        /// The bytes the shape needs.
        expected: usize,
        /// The bytes the file has.
        actual: u64,
    },
    /// The file could not be read.
    Io(String),
}

impl fmt::Display for OverlayError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            OverlayError::EmptyDimension { width, height } => {
                write!(f, "overlay width and height must be non-zero (got {width}x{height})")
            }
            OverlayError::DimensionTooLarge {
                width,
                height,
                maximum,
            } => write!(
                f,
                "overlay {width}x{height} exceeds the maximum {maximum} per side"
            ),
            OverlayError::ImageTooLarge {
                width,
                height,
                maximum,
            } => write!(
                f,
                "overlay {width}x{height} needs more than {maximum} bytes"
            ),
            OverlayError::FileTooLarge { bytes, maximum } => write!(
                f,
                "overlay file is {bytes} bytes; the maximum is {maximum}"
            ),
            OverlayError::LengthMismatch {
                width,
                height,
                expected,
                actual,
            } => write!(
                f,
                "overlay file has {actual} bytes; {width}x{height} RGBA needs {expected}"
            ),
            OverlayError::Io(message) => write!(f, "{message}"),
        }
    }
}

impl std::error::Error for OverlayError {}

/// Bytes `width * height * 4`, or why that shape is not usable.
fn overlay_len(width: u32, height: u32) -> Result<usize, OverlayError> {
    if width == 0 || height == 0 {
        return Err(OverlayError::EmptyDimension { width, height });
    }
    if width > MAX_OVERLAY_DIMENSION || height > MAX_OVERLAY_DIMENSION {
        return Err(OverlayError::DimensionTooLarge {
            width,
            height,
            maximum: MAX_OVERLAY_DIMENSION,
        });
    }
    let bytes = u64::from(width)
        .saturating_mul(u64::from(height))
        .saturating_mul(BYTES_PER_PIXEL as u64);
    if bytes > MAX_OVERLAY_BYTES {
        return Err(OverlayError::ImageTooLarge {
            width,
            height,
            maximum: MAX_OVERLAY_BYTES,
        });
    }
    usize::try_from(bytes).map_err(|_| OverlayError::ImageTooLarge {
        width,
        height,
        maximum: MAX_OVERLAY_BYTES,
    })
}

/// A validated, tightly packed RGBA8 image.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OverlayImage {
    width: u32,
    height: u32,
    pixels: Vec<u8>,
}

impl OverlayImage {
    /// Wrap caller-owned RGBA bytes, checking the shape and the size.
    pub fn new(width: u32, height: u32, pixels: Vec<u8>) -> Result<Self, OverlayError> {
        let expected = overlay_len(width, height)?;
        if pixels.len() != expected {
            return Err(OverlayError::LengthMismatch {
                width,
                height,
                expected,
                actual: pixels.len() as u64,
            });
        }
        Ok(Self {
            width,
            height,
            pixels,
        })
    }

    /// Read a tightly packed RGBA8 file of the declared shape.
    ///
    /// The file is read at most once, and never more than
    /// [`MAX_OVERLAY_BYTES`] plus one byte, so a wrong path or an absurd file
    /// cannot make the engine allocate without bound.
    pub fn load(path: &Path, width: u32, height: u32) -> Result<Self, OverlayError> {
        let expected = overlay_len(width, height)?;
        let file = File::open(path)
            .map_err(|error| OverlayError::Io(format!("read {}: {error}", path.display())))?;
        let length = file
            .metadata()
            .map_err(|error| OverlayError::Io(format!("read {}: {error}", path.display())))?
            .len();
        if length > MAX_OVERLAY_BYTES {
            return Err(OverlayError::FileTooLarge {
                bytes: length,
                maximum: MAX_OVERLAY_BYTES,
            });
        }
        let mut pixels = Vec::with_capacity(usize::try_from(length).unwrap_or(0));
        file.take(MAX_OVERLAY_BYTES + 1)
            .read_to_end(&mut pixels)
            .map_err(|error| OverlayError::Io(format!("read {}: {error}", path.display())))?;
        if pixels.len() as u64 > MAX_OVERLAY_BYTES {
            return Err(OverlayError::FileTooLarge {
                bytes: pixels.len() as u64,
                maximum: MAX_OVERLAY_BYTES,
            });
        }
        if pixels.len() != expected {
            return Err(OverlayError::LengthMismatch {
                width,
                height,
                expected,
                actual: pixels.len() as u64,
            });
        }
        Ok(Self {
            width,
            height,
            pixels,
        })
    }

    /// Visible width in pixels.
    pub fn width(&self) -> u32 {
        self.width
    }

    /// Visible height in pixels.
    pub fn height(&self) -> u32 {
        self.height
    }

    /// Tightly packed RGBA8 bytes, `width * height * 4` of them.
    pub fn pixels(&self) -> &[u8] {
        &self.pixels
    }
}

/// One overlay placed on the frame: an image, an offset and an opacity.
///
/// The offset may be negative to crop the overlay at the top or left edge, and
/// is clipped at the bottom and right edge. `opacity` is a percentage and
/// multiplies the image's own alpha; it is clamped to `0..=100`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Overlay {
    image: OverlayImage,
    x: i32,
    y: i32,
    opacity: u8,
}

impl Overlay {
    /// Place an image at `(x, y)` with `opacity` percent.
    pub fn new(image: OverlayImage, x: i32, y: i32, opacity: u8) -> Self {
        Self {
            image,
            x,
            y,
            opacity: opacity.min(100),
        }
    }

    /// Load a file and place it in one step.
    pub fn load(
        path: &Path,
        width: u32,
        height: u32,
        x: i32,
        y: i32,
        opacity: u8,
    ) -> Result<Self, OverlayError> {
        Ok(Self::new(
            OverlayImage::load(path, width, height)?,
            x,
            y,
            opacity,
        ))
    }

    /// The image being composited.
    pub fn image(&self) -> &OverlayImage {
        &self.image
    }

    /// Left edge, which may be negative.
    pub fn x(&self) -> i32 {
        self.x
    }

    /// Top edge, which may be negative.
    pub fn y(&self) -> i32 {
        self.y
    }

    /// Opacity in percent, `0..=100`.
    pub fn opacity(&self) -> u8 {
        self.opacity
    }

    /// Visible width of the image.
    pub fn width(&self) -> u32 {
        self.image.width
    }

    /// Visible height of the image.
    pub fn height(&self) -> u32 {
        self.image.height
    }

    /// Composite the image over the visible pixels of `frame`.
    ///
    /// Only the colour channels are written; the frame's alpha is preserved.
    /// Pixels outside the frame are clipped, and no memory is allocated.
    pub fn apply(&self, frame: &mut Frame) {
        if self.opacity == 0 {
            return;
        }
        let image_width = i64::from(self.image.width);
        let image_height = i64::from(self.image.height);
        let frame_width = i64::from(frame.width());
        let frame_height = i64::from(frame.height());
        let origin_x = i64::from(self.x);
        let origin_y = i64::from(self.y);

        // The overlay's source range that lands inside the frame.
        let start_x = (-origin_x).max(0);
        let start_y = (-origin_y).max(0);
        let end_x = (frame_width - origin_x).clamp(0, image_width);
        let end_y = (frame_height - origin_y).clamp(0, image_height);
        if start_x >= end_x || start_y >= end_y {
            return;
        }

        let opacity = u32::from(self.opacity);
        let stride = self.image.width as usize * BYTES_PER_PIXEL;
        for source_y in start_y..end_y {
            let frame_y = (origin_y + source_y) as u32;
            let row = frame.row_mut(frame_y);
            for source_x in start_x..end_x {
                let source_offset = source_y as usize * stride + source_x as usize * BYTES_PER_PIXEL;
                let alpha = u32::from(self.image.pixels[source_offset + 3]);
                let weight = alpha * opacity;
                if weight == 0 {
                    continue;
                }
                let frame_x = origin_x + source_x;
                let destination = frame_x as usize * BYTES_PER_PIXEL;
                for channel in 0..3 {
                    let source = u32::from(self.image.pixels[source_offset + channel]);
                    let existing = u32::from(row[destination + channel]);
                    let blended =
                        (source * weight + existing * (ALPHA_SCALE - weight) + ALPHA_ROUND)
                            / ALPHA_SCALE;
                    row[destination + channel] = blended as u8;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    /// A unique directory under the system temp directory.
    fn temp_dir(label: &str) -> std::path::PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|duration| duration.as_nanos())
            .unwrap_or(0);
        let path = std::env::temp_dir().join(format!(
            "jawn-video-overlay-{label}-{}-{nanos}",
            std::process::id()
        ));
        let _ = fs::create_dir_all(&path);
        path
    }

    /// A solid frame.
    fn solid(width: u32, height: u32, rgba: [u8; 4]) -> Frame {
        let mut frame = Frame::new(width, height, 0);
        for y in 0..height {
            for x in 0..width {
                frame.set_pixel(x, y, rgba);
            }
        }
        frame
    }

    #[test]
    fn a_blended_pixel_uses_source_over_and_a_transparent_one_is_left_alone() {
        // Overlay 2x2 placed at (1, 1) on a 4x4 black frame.
        let mut pixels = vec![0u8; 2 * 2 * 4];
        // (0, 0): opaque-ish red, alpha 128.
        pixels[0..4].copy_from_slice(&[255, 0, 0, 128]);
        // (1, 1): fully transparent green.
        pixels[12..16].copy_from_slice(&[0, 255, 0, 0]);
        let image = OverlayImage::new(2, 2, pixels).expect("a 2x2 image");
        let overlay = Overlay::new(image, 1, 1, 100);
        let mut frame = solid(4, 4, [0, 0, 0, 255]);

        overlay.apply(&mut frame);

        // (255 * 12800 + 0 + 12750) / 25500 = 128.
        assert_eq!(frame.pixel(1, 1), Some([128, 0, 0, 255]));
        // The transparent pixel in the overlay leaves the frame unchanged.
        assert_eq!(frame.pixel(2, 2), Some([0, 0, 0, 255]));
        // Outside the overlay nothing moved either.
        assert_eq!(frame.pixel(0, 0), Some([0, 0, 0, 255]));
    }

    #[test]
    fn an_offset_clips_at_both_edges() {
        // Four distinct colours so the surviving source pixel is identifiable.
        let mut pixels = Vec::with_capacity(2 * 2 * 4);
        pixels.extend_from_slice(&[10, 0, 0, 255]);
        pixels.extend_from_slice(&[20, 0, 0, 255]);
        pixels.extend_from_slice(&[30, 0, 0, 255]);
        pixels.extend_from_slice(&[40, 0, 0, 255]);
        let image = OverlayImage::new(2, 2, pixels).expect("a 2x2 image");

        // Bottom-right overlap: only source (0, 0) lands, at frame (1, 1).
        let mut frame = solid(2, 2, [0, 0, 0, 255]);
        Overlay::new(image.clone(), 1, 1, 100).apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([0, 0, 0, 255]));
        assert_eq!(frame.pixel(1, 1), Some([10, 0, 0, 255]));

        // Negative offset: only source (1, 1) lands, at frame (0, 0).
        let mut frame = solid(2, 2, [0, 0, 0, 255]);
        Overlay::new(image, -1, -1, 100).apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([40, 0, 0, 255]));
        assert_eq!(frame.pixel(1, 1), Some([0, 0, 0, 255]));
    }

    #[test]
    fn opacity_zero_leaves_the_frame_and_one_hundred_replaces_the_colour() {
        let image = OverlayImage::new(1, 1, vec![200, 100, 50, 255]).expect("a 1x1 image");

        let mut frame = solid(1, 1, [7, 8, 9, 77]);
        Overlay::new(image.clone(), 0, 0, 0).apply(&mut frame);
        assert_eq!(frame.pixel(0, 0), Some([7, 8, 9, 77]));

        let mut frame = solid(1, 1, [7, 8, 9, 77]);
        Overlay::new(image, 0, 0, 100).apply(&mut frame);
        // Full alpha and full opacity put the source colour in exactly, and
        // the frame's own alpha is untouched.
        assert_eq!(frame.pixel(0, 0), Some([200, 100, 50, 77]));
    }

    #[test]
    fn opacity_clamps_above_one_hundred() {
        let image = OverlayImage::new(1, 1, vec![200, 100, 50, 255]).expect("a 1x1 image");
        let overlay = Overlay::new(image, 0, 0, 250);
        assert_eq!(overlay.opacity(), 100);
    }

    #[test]
    fn a_file_must_match_its_declared_length() {
        let dir = temp_dir("length");
        let path = dir.join("overlay.rgba");
        fs::write(&path, vec![0u8; 8]).expect("write the temp file");

        let error = OverlayImage::load(&path, 2, 2).expect_err("8 bytes is not 2x2 RGBA");
        assert_eq!(
            error,
            OverlayError::LengthMismatch {
                width: 2,
                height: 2,
                expected: 16,
                actual: 8,
            }
        );

        fs::write(&path, vec![0u8; 16]).expect("write the right length");
        let image = OverlayImage::load(&path, 2, 2).expect("16 bytes is 2x2 RGBA");
        assert_eq!(image.width(), 2);
        assert_eq!(image.height(), 2);
        assert_eq!(image.pixels().len(), 16);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn bad_dimensions_are_refused_without_reading_a_file() {
        let dir = temp_dir("dims");
        let path = dir.join("missing.rgba");

        assert_eq!(
            OverlayImage::load(&path, 0, 2),
            Err(OverlayError::EmptyDimension {
                width: 0,
                height: 2
            })
        );
        assert_eq!(
            OverlayImage::load(&path, 2, 0),
            Err(OverlayError::EmptyDimension {
                width: 2,
                height: 0
            })
        );
        assert_eq!(
            OverlayImage::load(&path, MAX_OVERLAY_DIMENSION + 1, 1),
            Err(OverlayError::DimensionTooLarge {
                width: MAX_OVERLAY_DIMENSION + 1,
                height: 1,
                maximum: MAX_OVERLAY_DIMENSION,
            })
        );
        // A legal side pair whose bytes exceed the cap is refused by size.
        match OverlayImage::load(&path, 8192, 8192) {
            Err(OverlayError::ImageTooLarge { .. }) => {}
            other => panic!("expected ImageTooLarge, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn an_oversized_file_is_refused_before_it_is_read() {
        let dir = temp_dir("oversize");
        let path = dir.join("overlay.rgba");
        // A sparse file: cheap to create, and the length is what is checked.
        let file = File::create(&path).expect("create the temp file");
        file.set_len(MAX_OVERLAY_BYTES + 1).expect("size the file");
        drop(file);

        match OverlayImage::load(&path, 4096, 4096) {
            Err(OverlayError::FileTooLarge { bytes, maximum }) => {
                assert_eq!(bytes, MAX_OVERLAY_BYTES + 1);
                assert_eq!(maximum, MAX_OVERLAY_BYTES);
            }
            other => panic!("expected FileTooLarge, got {other:?}"),
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
