//! Phase 0 effect benchmark for the video frame graph.
//!
//! Run from `engine/`:
//!
//! ```text
//! cargo run --release -p jawn-video --example effect_bench
//! ```
//!
//! It measures the pure-Rust effect chain only: no decoder, encoder, GPU or
//! network. The long run is 54,000 frames, which is thirty minutes at 30 fps;
//! it is there to prove the pipeline allocates nothing per frame and that RSS
//! stays flat. Wrap the command in `/usr/bin/time -v` for peak RSS.

use std::fs;
use std::time::Instant;

use jawn_video::{Brightness, Cartoon, Frame, Grayscale, Mirror, Pipeline};

fn fill(frame: &mut Frame) {
    let width = frame.width();
    let height = frame.height();
    for y in 0..height {
        for x in 0..width {
            let r = (x * 7 + y * 3) as u8;
            let g = (x * 2 + y * 11) as u8;
            let b = (x * 13 + y * 5) as u8;
            frame.set_pixel(x, y, [r, g, b, 255]);
        }
    }
}

fn checksum(frame: &Frame) -> u64 {
    frame
        .data()
        .iter()
        .step_by(97)
        .fold(0u64, |sum, byte| sum.wrapping_add(u64::from(*byte)))
}

fn rss_kb() -> Option<u64> {
    let status = fs::read_to_string("/proc/self/status").ok()?;
    let line = status.lines().find(|line| line.starts_with("VmRSS:"))?;
    line.split_whitespace().nth(1)?.parse().ok()
}

fn pipeline(chain: &str) -> Pipeline {
    let mut pipeline = Pipeline::new();
    match chain {
        "grayscale" => {
            pipeline.push(Grayscale);
        }
        "mirror" => {
            pipeline.push(Mirror);
        }
        "brightness" => {
            pipeline.push(Brightness::new(12));
        }
        "cartoon" => {
            pipeline.push(Cartoon::default());
        }
        _ => {
            pipeline
                .push(Grayscale)
                .push(Mirror)
                .push(Brightness::new(12));
        }
    }
    pipeline
}

fn run(name: &str, width: u32, height: u32, frames: u32, chain: &str) -> (f64, f64, f64, u64) {
    let mut frame = Frame::new(width, height, 0);
    fill(&mut frame);
    let pipeline = pipeline(chain);
    let mut times = Vec::with_capacity(frames as usize);
    for i in 0..frames {
        frame.set_pts(i64::from(i) * 33_333_333);
        let started = Instant::now();
        pipeline.apply(&mut frame);
        times.push(started.elapsed().as_secs_f64() * 1000.0);
    }
    times.sort_by(|a, b| a.partial_cmp(b).expect("frame times are finite"));
    let total: f64 = times.iter().sum();
    let p50 = times[times.len() / 2];
    let p95 = times[(times.len() * 95) / 100];
    println!(
        "{name}\t{width}x{height}\t{chain}\t{frames}\t{:.3}\t{:.3}\t{:.3}\t{:.1}\t{}",
        total / f64::from(frames),
        p50,
        p95,
        f64::from(frames) / (total / 1000.0),
        checksum(&frame)
    );
    (total, p50, p95, checksum(&frame))
}

fn main() {
    println!("run\tresolution\tchain\tframes\tms_per_frame\tp50_ms\tp95_ms\tfps\tchecksum");
    let start_rss = rss_kb();

    for (width, height, name) in [(1280u32, 720u32, "720p"), (1920u32, 1080u32, "1080p")] {
        run(&format!("{name}-gray"), width, height, 300, "grayscale");
        run(&format!("{name}-mirror"), width, height, 300, "mirror");
        run(&format!("{name}-bright"), width, height, 300, "brightness");
        run(&format!("{name}-cartoon"), width, height, 300, "cartoon");
        run(&format!("{name}-chain3"), width, height, 600, "chain3");
    }

    // Thirty minutes at 30 fps. A per-frame allocation would show as RSS growth
    // long before this ends.
    let before = rss_kb();
    run("720p-30min", 1280, 720, 54_000, "chain3");
    let after = rss_kb();

    if let (Some(start), Some(before), Some(after)) = (start_rss, before, after) {
        println!("rss_kb_start\t{start}\nrss_kb_before_long\t{before}\nrss_kb_after_long\t{after}");
    }
}
