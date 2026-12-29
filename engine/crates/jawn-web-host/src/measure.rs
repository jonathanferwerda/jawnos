//! Per-machine measurement helpers for `jawn-web` (A4.5).
//!
//! The A4.5 quality gate records startup/idle/active CPU, RSS/PSS and frame
//! numbers on the box, laptop and phone before choosing a default backend.
//! This module gives every machine the same sample shape: parse/first-frame
//! startup time, per-frame timing over N frames, process CPU time and RSS from
//! `/proc` on Linux, and a JSON line the report can bank. A host that runs
//! idle sleeps can sample `sample_process()` before and after the idle window.

use std::time::Instant;

use crate::Page;

/// One process-level sample (Linux `/proc`; `None` where unavailable).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct ProcessSample {
    /// Resident set size in KiB.
    pub rss_kb: u64,
    /// User+system CPU time in milliseconds.
    pub cpu_ms: f64,
}

/// One page/backend measurement result.
#[derive(Clone, Debug, PartialEq)]
pub struct Measurement {
    pub machine: String,
    pub backend: String,
    /// First parse/first-frame time in milliseconds.
    pub startup_ms: f64,
    /// Average frame time over all measured frames in milliseconds.
    pub frame_ms: f64,
    /// Total time for the measured frames in milliseconds.
    pub active_ms: f64,
    pub frames: u64,
    /// Process CPU time used during the measurement in milliseconds.
    pub cpu_ms: f64,
    /// Process RSS after the measurement in KiB.
    pub rss_kb: u64,
}

impl Measurement {
    /// One-line JSON record for the measurement report/test bank.
    pub fn to_json(&self) -> String {
        format!(
            "{{\"machine\":\"{}\",\"backend\":\"{}\",\"startup_ms\":{:.3},\"frame_ms\":{:.3},\"active_ms\":{:.3},\"frames\":{},\"cpu_ms\":{:.3},\"rss_kb\":{}}}",
            json_escape(&self.machine),
            json_escape(&self.backend),
            self.startup_ms,
            self.frame_ms,
            self.active_ms,
            self.frames,
            self.cpu_ms,
            self.rss_kb
        )
    }
}

fn json_escape(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            ch if ch.is_control() => out.push('?'),
            ch => out.push(ch),
        }
    }
    out
}

fn millis(elapsed: std::time::Duration) -> f64 {
    elapsed.as_secs_f64() * 1000.0
}

/// Sample the current process's RSS and CPU time from `/proc` (Linux).
pub fn sample_process() -> Option<ProcessSample> {
    let statm = std::fs::read_to_string("/proc/self/statm").ok()?;
    let pages: u64 = statm.split_whitespace().nth(1)?.parse().ok()?;
    // Linux reports resident pages; the usual page size is 4096 bytes (4 KiB).
    let rss_kb = pages.saturating_mul(4);
    let stat = std::fs::read_to_string("/proc/self/stat").ok()?;
    let after_comm = stat.rsplit_once(')')?.1.trim();
    let fields: Vec<&str> = after_comm.split_whitespace().collect();
    // After `(comm)` the fields are state(3) ... utime(14) index 11,
    // stime(15) index 12.
    let utime: u64 = fields.get(11)?.parse().ok()?;
    let stime: u64 = fields.get(12)?.parse().ok()?;
    // `/proc` ticks are USER_HZ (100 on Linux) => 10 ms per tick.
    let cpu_ms = (utime.saturating_add(stime)) as f64 * 10.0;
    Some(ProcessSample { rss_kb, cpu_ms })
}

fn machine_name() -> String {
    if let Ok(name) = std::env::var("JAWN_WEB_MACHINE") {
        if !name.trim().is_empty() {
            return name;
        }
    }
    if let Ok(host) = std::fs::read_to_string("/etc/hostname") {
        let trimmed = host.trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    "local".to_string()
}

/// Measure a page: startup (first frame), active frames, CPU delta and RSS.
/// `frames` is clamped to at least 1.
pub fn measure_page(page: &Page, width: i32, height: i32, frames: u64) -> Measurement {
    let frames = frames.max(1);
    let before = sample_process();
    let start = Instant::now();
    let _ = page.frame(width, height);
    let startup_ms = millis(start.elapsed());
    for _ in 1..frames {
        let _ = page.frame(width, height);
    }
    let active_ms = millis(start.elapsed());
    let frame_ms = active_ms / frames as f64;
    let after = sample_process();
    let cpu_ms = match (&before, &after) {
        (Some(before), Some(after)) => (after.cpu_ms - before.cpu_ms).max(0.0),
        _ => 0.0,
    };
    Measurement {
        machine: machine_name(),
        backend: std::env::var("JAWN_WEB_BACKEND").unwrap_or_else(|_| "default".to_string()),
        startup_ms,
        frame_ms,
        active_ms,
        frames,
        cpu_ms,
        rss_kb: after.map(|sample| sample.rss_kb).unwrap_or(0),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn measure_page_reports_frames_startup_cpu_rss_and_json() {
        let page = Page::parse("<style>p{color:red}</style><body><p>hello</p></body>");
        let measurement = measure_page(&page, 64, 32, 3);
        assert_eq!(measurement.frames, 3);
        assert!(measurement.startup_ms >= 0.0);
        assert!(measurement.frame_ms >= 0.0);
        assert!(measurement.active_ms >= measurement.startup_ms);
        assert!(measurement.cpu_ms >= 0.0);
        let json = measurement.to_json();
        assert!(json.contains("\"frames\":3"), "{json}");
        assert!(json.contains("\"startup_ms\":"), "{json}");
        assert!(json.contains("\"rss_kb\":"), "{json}");
        // frames below 1 are clamped.
        let one = measure_page(&page, 16, 16, 0);
        assert_eq!(one.frames, 1);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn sample_process_reads_linux_proc() {
        let sample = sample_process().expect("/proc/self should be readable on Linux");
        assert!(sample.rss_kb > 0, "{sample:?}");
        assert!(sample.cpu_ms >= 0.0);
    }

    #[test]
    fn json_escape_handles_quotes_and_control_characters() {
        let measurement = Measurement {
            machine: "box\"1".to_string(),
            backend: "spider\nmonkey".to_string(),
            startup_ms: 1.5,
            frame_ms: 0.5,
            active_ms: 4.5,
            frames: 3,
            cpu_ms: 2.0,
            rss_kb: 1024,
        };
        let json = measurement.to_json();
        assert!(json.contains("box\\\"1"), "{json}");
        assert!(json.contains("spider\\nmonkey"), "{json}");
    }
}
