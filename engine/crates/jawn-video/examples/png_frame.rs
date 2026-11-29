//! Write a synthetic frame to a real PNG, for eyeballing the sink.
//!
//! Run from `engine/`:
//!
//! ```text
//! cargo run -p jawn-video --example png_frame -- /tmp/jawn-video-png
//! magick identify /tmp/jawn-video-png/frame_000000.png
//! ```
//!
//! The first argument is the output directory, defaulting to
//! `/tmp/jawn-video-png`. It writes two 320x180 frames through the test-pattern
//! source and the PNG sink, so it exercises both halves of the seam without a
//! decoder or any external crate.

use jawn_video::{FrameRate, PngFileSink, Sink, Source, TestPatternSource};

fn main() {
    let directory = std::env::args()
        .nth(1)
        .unwrap_or_else(|| "/tmp/jawn-video-png".to_string());

    let mut source = TestPatternSource::bars(320, 180, FrameRate::hz(30), Some(2));
    let mut sink = PngFileSink::new(&directory, "frame");

    while let Some(frame) = source.next_frame().expect("the test source never errors") {
        let path = sink.next_path();
        sink.write(&frame).expect("write the PNG");
        println!("{} ({} ns)", path.display(), frame.pts());
    }
    sink.finish().expect("finish the sink");
}
