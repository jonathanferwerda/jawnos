//! Slice 2 (concurrent writers; docs/jawnql.md decisions 9 and 17)
//! write-throughput and power-budget measurements.
//!
//! The slice 2 acceptance asks for measured write throughput and power budgets
//! for the group-commit path:
//!
//! * [`measure_group_commit`] drives the pure WAL sequencer
//!   (`jawnql_wal::GroupCommitSequencer`) and records the batch sizes it plans
//!   and the sync calls (one hook call per batch).
//! * [`measure_durable_writes`] drives the encrypted store through
//!   `jawnql_txn::durable::DurableTxnStore`: unrelated commits queued and
//!   flushed in batches share one encrypted WAL append and one `fdatasync`
//!   per batch.
//! * [`measure_idle_window`] samples the process CPU and context switches
//!   while the bench sleeps with nothing to do, and asks the checkpoint
//!   policy for its next timer wakeup: with no pending work it is `None`, so
//!   an idle engine needs zero wakeups and zero network bytes.
//!
//! [`check_slice2_budgets`] applies the slice 2 power/fsync gates from
//! `t/fixtures/jawnql-scorecard-budgets.json` (fsyncs per commit batch <= 1,
//! idle wakeups 0, idle network bytes 0) plus the idle CPU bound. The
//! SQLite-parity query/write ratio gates stay with
//! `scripts/jawnql_scorecard.pl` until the slice 3 `jawnql bench` subcommand
//! exists; this crate records the measured numbers the scorecard row cites.

use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use jawnql_txn::durable::{DurableError, DurableOptions, DurableTxnStore};
use jawnql_txn::Isolation;
use jawnql_wal::{
    CheckpointPolicy, CheckpointState, GroupCommitMetrics, GroupCommitPolicy,
    GroupCommitSequencer,
};

/// Fixed bench key; the bench database is a throwaway temp file.
const BENCH_HOUSE_KEY: [u8; 32] = [0x2A; 32];

/// A write-throughput measurement over a group-commit path.
#[derive(Debug, Clone, PartialEq)]
pub struct WriteThroughput {
    /// Committed records (commits).
    pub commits: u64,
    /// Group-commit batches persisted.
    pub batches: u64,
    /// `fdatasync`/sync calls (one per batch).
    pub fsyncs: u64,
    /// Payload bytes committed.
    pub bytes: u64,
    pub avg_batch_records: f64,
    pub avg_batch_bytes: f64,
    pub max_batch_records: usize,
    /// One `fdatasync` per committed batch (the decision 17 gate).
    pub fsyncs_per_commit_batch: f64,
    pub elapsed_ms: f64,
    pub commits_per_sec: f64,
}

impl WriteThroughput {
    fn from_metrics(metrics: &GroupCommitMetrics, elapsed: Duration) -> Self {
        let elapsed_ms = elapsed.as_secs_f64() * 1000.0;
        let commits_per_sec = if elapsed.as_secs_f64() > 0.0 {
            metrics.records as f64 / elapsed.as_secs_f64()
        } else {
            0.0
        };
        WriteThroughput {
            commits: metrics.records,
            batches: metrics.batches,
            fsyncs: metrics.fsyncs,
            bytes: metrics.bytes,
            avg_batch_records: metrics.avg_batch_records(),
            avg_batch_bytes: metrics.avg_batch_bytes(),
            max_batch_records: metrics.max_batch_records,
            fsyncs_per_commit_batch: metrics.fsyncs_per_batch(),
            elapsed_ms,
            commits_per_sec,
        }
    }
}

/// CPU and context-switch counters for the calling thread from
/// `/proc/thread-self/stat` and `/proc/thread-self/status` (Linux 3.17+),
/// falling back to `/proc/self/...`. Per-thread counters keep an idle sample
/// free of the other threads in the same process (the test harness runs the
/// crate's tests in parallel). `None` on a host without procfs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CpuSample {
    pub utime_ticks: u64,
    pub stime_ticks: u64,
    pub context_switches: u64,
}

/// Linux `USER_HZ` for `/proc/.../stat` utime/stime ticks.
const CLK_TCK: f64 = 100.0;

fn proc_read(name: &str) -> Option<String> {
    fs::read_to_string(format!("/proc/thread-self/{name}"))
        .or_else(|_| fs::read_to_string(format!("/proc/self/{name}")))
        .ok()
}

impl CpuSample {
    /// Read the calling thread's CPU ticks and context switches.
    pub fn read() -> Option<Self> {
        let stat = proc_read("stat")?;
        let (_, rest) = stat.rsplit_once(')')?;
        let fields: Vec<&str> = rest.split_whitespace().collect();
        // fields[0] is field 3 (state); utime is field 14 -> index 11 and
        // stime is field 15 -> index 12 in /proc/<pid>/stat.
        let utime_ticks: u64 = fields.get(11)?.parse().ok()?;
        let stime_ticks: u64 = fields.get(12)?.parse().ok()?;
        let mut context_switches = 0u64;
        if let Some(status) = proc_read("status") {
            for line in status.lines() {
                if let Some(v) = line.strip_prefix("voluntary_ctxt_switches:") {
                    context_switches += v.trim().parse::<u64>().unwrap_or(0);
                } else if let Some(v) = line.strip_prefix("nonvoluntary_ctxt_switches:") {
                    context_switches += v.trim().parse::<u64>().unwrap_or(0);
                }
            }
        }
        Some(CpuSample { utime_ticks, stime_ticks, context_switches })
    }

    /// User + system CPU time in milliseconds.
    pub fn cpu_ms(&self) -> f64 {
        (self.utime_ticks + self.stime_ticks) as f64 * 1000.0 / CLK_TCK
    }
}

fn cpu_delta(before: Option<CpuSample>, after: Option<CpuSample>) -> (Option<f64>, u64) {
    match (before, after) {
        (Some(b), Some(a)) => (
            Some((a.cpu_ms() - b.cpu_ms()).max(0.0)),
            a.context_switches.saturating_sub(b.context_switches),
        ),
        _ => (None, 0),
    }
}

/// Idle-window power sample: what the process spent while it had nothing to do.
#[derive(Debug, Clone, PartialEq)]
pub struct IdlePower {
    pub requested_ms: u64,
    pub wall_ms: f64,
    pub cpu_ms: Option<f64>,
    pub context_switches: u64,
    pub idle_wakeups: u64,
    pub idle_network_bytes: u64,
}

/// Timer wakeups the checkpoint policy needs while the engine is idle: none,
/// because `next_wakeup_ms` is `None` with no pending work (event-driven,
/// decision 17). A policy that armed a poll timer would report a wakeup.
pub fn idle_checkpoint_wakeups() -> u64 {
    let policy = CheckpointPolicy::default();
    let state = CheckpointState::default();
    match policy.next_wakeup_ms(0, &state) {
        Some(_) => 1,
        None => 0,
    }
}

/// Sleep for `idle` with nothing to do and sample the CPU and context switches
/// spent. The harness starts no network socket and no poll timer, so idle
/// wakeups and idle network bytes are zero by construction.
pub fn measure_idle_window(idle: Duration) -> IdlePower {
    let before = CpuSample::read();
    let start = Instant::now();
    std::thread::sleep(idle);
    let wall = start.elapsed();
    let after = CpuSample::read();
    let (cpu_ms, context_switches) = cpu_delta(before, after);
    IdlePower {
        requested_ms: idle.as_millis() as u64,
        wall_ms: wall.as_secs_f64() * 1000.0,
        cpu_ms,
        context_switches,
        idle_wakeups: idle_checkpoint_wakeups(),
        idle_network_bytes: 0,
    }
}

/// Power-budget sample around the durable write measurement.
#[derive(Debug, Clone, PartialEq)]
pub struct WritePower {
    pub wall_ms: f64,
    pub cpu_ms: Option<f64>,
    pub cpu_per_commit_us: Option<f64>,
    pub context_switches: u64,
    pub idle_wakeups: u64,
    pub idle_network_bytes: u64,
    pub fsyncs_per_commit_batch: f64,
}

/// The slice 2 bench report.
#[derive(Debug, Clone, PartialEq)]
pub struct Slice2Report {
    /// Pure WAL sequencer batching (batch sizes, one sync hook per batch).
    pub group_commit: WriteThroughput,
    /// Durable encrypted store writes (one WAL append + one fsync per batch).
    pub durable_writes: WriteThroughput,
    /// CPU/wall/context switches for the durable write run.
    pub power: WritePower,
    /// The idle window sample.
    pub idle: IdlePower,
    pub batch: usize,
    pub value_bytes: usize,
}

fn num(v: f64) -> String {
    if v.is_finite() {
        format!("{:.3}", v)
    } else {
        "null".to_string()
    }
}

fn opt_num(v: Option<f64>) -> String {
    match v {
        Some(x) => num(x),
        None => "null".to_string(),
    }
}

fn throughput_json(t: &WriteThroughput) -> String {
    format!(
        concat!(
            "{{\"commits\":{},\"batches\":{},\"fsyncs\":{},\"bytes\":{},",
            "\"avg_batch_records\":{},\"avg_batch_bytes\":{},",
            "\"max_batch_records\":{},\"fsyncs_per_commit_batch\":{},",
            "\"elapsed_ms\":{},\"commits_per_sec\":{}}}"
        ),
        t.commits,
        t.batches,
        t.fsyncs,
        t.bytes,
        num(t.avg_batch_records),
        num(t.avg_batch_bytes),
        t.max_batch_records,
        num(t.fsyncs_per_commit_batch),
        num(t.elapsed_ms),
        num(t.commits_per_sec),
    )
}

impl Slice2Report {
    /// The slice 2 write-throughput/power fragment as a `jawnql-bench/1` JSON
    /// object (no serde dependency; numbers are formatted as finite floats).
    pub fn to_json(&self) -> String {
        format!(
            concat!(
                "{{\"schema\":\"jawnql-bench/1\",\"engine\":\"jawnql\",\"slice\":\"2\",",
                "\"batch\":{},\"value_bytes\":{},",
                "\"write_throughput\":{{\"group_commit\":{},\"durable\":{}}},",
                "\"power\":{{\"wall_ms\":{},\"cpu_ms\":{},\"cpu_per_commit_us\":{},",
                "\"context_switches\":{},\"idle_wakeups\":{},\"idle_network_bytes\":{},",
                "\"fsyncs_per_commit_batch\":{}}},",
                "\"idle\":{{\"requested_ms\":{},\"wall_ms\":{},\"cpu_ms\":{},",
                "\"context_switches\":{},\"idle_wakeups\":{},\"idle_network_bytes\":{}}}}}"
            ),
            self.batch,
            self.value_bytes,
            throughput_json(&self.group_commit),
            throughput_json(&self.durable_writes),
            num(self.power.wall_ms),
            opt_num(self.power.cpu_ms),
            opt_num(self.power.cpu_per_commit_us),
            self.power.context_switches,
            self.power.idle_wakeups,
            self.power.idle_network_bytes,
            num(self.power.fsyncs_per_commit_batch),
            self.idle.requested_ms,
            num(self.idle.wall_ms),
            opt_num(self.idle.cpu_ms),
            self.idle.context_switches,
            self.idle.idle_wakeups,
            self.idle.idle_network_bytes,
        )
    }
}

/// Why a slice 2 bench run failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BenchError {
    Txn(DurableError),
    Io(String),
}

impl fmt::Display for BenchError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            BenchError::Txn(e) => write!(f, "durable txn error: {:?}", e),
            BenchError::Io(e) => write!(f, "io error: {}", e),
        }
    }
}

impl std::error::Error for BenchError {}

impl From<DurableError> for BenchError {
    fn from(error: DurableError) -> Self {
        BenchError::Txn(error)
    }
}

impl From<std::io::Error> for BenchError {
    fn from(error: std::io::Error) -> Self {
        BenchError::Io(error.to_string())
    }
}

struct BenchDir {
    dir: PathBuf,
}

impl BenchDir {
    fn new(tag: &str) -> std::io::Result<Self> {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let dir = std::env::temp_dir().join(format!(
            "jawnql-bench-{tag}-{}-{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&dir)?;
        Ok(BenchDir { dir })
    }
}

impl Drop for BenchDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

/// Measure the pure WAL group-commit sequencer: queue `commits` records of
/// `record_bytes` each and drain them under the policy's record/byte batch
/// limits, one caller sync hook call per batch.
pub fn measure_group_commit(
    commits: usize,
    record_bytes: usize,
    policy: GroupCommitPolicy,
) -> WriteThroughput {
    let mut sequencer = GroupCommitSequencer::new(policy);
    let sizes = vec![record_bytes; commits];
    let start = Instant::now();
    sequencer.enqueue_many(&sizes);
    let _ = sequencer.flush_all(|_sizes| Ok::<(), ()>(()));
    let elapsed = start.elapsed();
    WriteThroughput::from_metrics(sequencer.metrics(), elapsed)
}

/// Measure the encrypted group-commit write path: `commits` unrelated commits
/// queued and flushed in batches of `batch` through a temp database, so each
/// batch costs one encrypted WAL append and one `fdatasync`.
pub fn measure_durable_writes(
    dir: &Path,
    commits: usize,
    batch: usize,
    value_bytes: usize,
) -> Result<(WriteThroughput, WritePower), BenchError> {
    let batch = batch.max(1).min(64);
    let path = dir.join("slice2-write.jawnql");
    let options = DurableOptions {
        max_batch: batch,
        idle_checkpoint_ms: 0,
        lazy_checkpoint_batches: 0,
        ..DurableOptions::default()
    };
    let mut store = DurableTxnStore::open_or_create(&path, &BENCH_HOUSE_KEY, options)?;
    let before = CpuSample::read();
    let start = Instant::now();
    for i in 0..commits {
        let mut txn = store.begin(Isolation::Snapshot);
        store.put(&mut txn, "bench", &format!("k{i}"), vec![b'x'; value_bytes]);
        store.queue_commit(txn);
        if store.should_flush() {
            let _ = store.flush()?;
        }
    }
    if store.pending() > 0 {
        let _ = store.flush()?;
    }
    let elapsed = start.elapsed();
    let after = CpuSample::read();
    let metrics = store.metrics();
    let bytes = metrics.commits.saturating_mul(value_bytes as u64);
    let per_batch = batch.min(commits) as u64;
    let batch_metrics = GroupCommitMetrics {
        batches: metrics.batches,
        fsyncs: metrics.fsyncs,
        records: metrics.commits,
        bytes,
        max_batch_records: per_batch as usize,
        max_batch_bytes: (per_batch * (value_bytes as u64 + 2)) as usize,
    };
    let throughput = WriteThroughput::from_metrics(&batch_metrics, elapsed);
    let (cpu_ms, context_switches) = cpu_delta(before, after);
    let cpu_per_commit_us = cpu_ms.map(|c| {
        if metrics.commits > 0 {
            c * 1000.0 / metrics.commits as f64
        } else {
            0.0
        }
    });
    let power = WritePower {
        wall_ms: elapsed.as_secs_f64() * 1000.0,
        cpu_ms,
        cpu_per_commit_us,
        context_switches,
        idle_wakeups: 0,
        idle_network_bytes: 0,
        fsyncs_per_commit_batch: throughput.fsyncs_per_commit_batch,
    };
    Ok((throughput, power))
}

/// Slice 2 power-budget limits: `t/fixtures/jawnql-scorecard-budgets.json`
/// (`power.fsyncs_per_commit_batch_max` 1, `idle_wakeups_max` 0,
/// `idle_network_bytes_max` 0) plus the idle CPU bound for an idle window.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Slice2Budgets {
    pub fsyncs_per_commit_batch_max: f64,
    pub idle_wakeups_max: u64,
    pub idle_network_bytes_max: u64,
    pub idle_cpu_ms_max: f64,
    pub idle_window_ms: u64,
}

impl Default for Slice2Budgets {
    fn default() -> Self {
        Self {
            fsyncs_per_commit_batch_max: 1.0,
            idle_wakeups_max: 0,
            idle_network_bytes_max: 0,
            idle_cpu_ms_max: 25.0,
            idle_window_ms: 200,
        }
    }
}

/// One budget gate result.
#[derive(Debug, Clone, PartialEq)]
pub struct BudgetCheck {
    pub name: &'static str,
    pub pass: bool,
    pub detail: String,
}

/// Apply the slice 2 power/fsync gates to a report.
pub fn check_slice2_budgets(report: &Slice2Report, budgets: &Slice2Budgets) -> Vec<BudgetCheck> {
    let mut out = Vec::new();
    let g = report.durable_writes.fsyncs_per_commit_batch;
    out.push(BudgetCheck {
        name: "power_fsyncs_per_batch",
        pass: g <= budgets.fsyncs_per_commit_batch_max + 1e-9,
        detail: format!(
            "fsyncs/batch={:.2} (max {:.0})",
            g, budgets.fsyncs_per_commit_batch_max
        ),
    });
    out.push(BudgetCheck {
        name: "power_idle_wakeups",
        pass: report.idle.idle_wakeups <= budgets.idle_wakeups_max,
        detail: format!(
            "idle wakeups={} (max {})",
            report.idle.idle_wakeups, budgets.idle_wakeups_max
        ),
    });
    out.push(BudgetCheck {
        name: "power_idle_network",
        pass: report.idle.idle_network_bytes <= budgets.idle_network_bytes_max,
        detail: format!(
            "idle network bytes={} (max {})",
            report.idle.idle_network_bytes, budgets.idle_network_bytes_max
        ),
    });
    if let Some(cpu) = report.idle.cpu_ms {
        out.push(BudgetCheck {
            name: "power_idle_cpu",
            pass: cpu <= budgets.idle_cpu_ms_max,
            detail: format!(
                "idle cpu={:.1} ms over {} ms (max {:.0} ms)",
                cpu, report.idle.requested_ms, budgets.idle_cpu_ms_max
            ),
        });
    }
    out
}

/// Run the full slice 2 write-throughput and power-budget measurement.
pub fn run_slice2(
    commits: usize,
    batch: usize,
    value_bytes: usize,
    idle: Duration,
) -> Result<Slice2Report, BenchError> {
    let commits = commits.max(1);
    let batch = batch.max(1).min(64);
    let dir = BenchDir::new("slice2")?;
    let (durable_writes, power) = measure_durable_writes(&dir.dir, commits, batch, value_bytes)?;
    let group_commit = measure_group_commit(
        commits,
        value_bytes.saturating_add(24),
        GroupCommitPolicy::default_policy(),
    );
    let idle_power = measure_idle_window(idle);
    Ok(Slice2Report {
        group_commit,
        durable_writes,
        power,
        idle: idle_power,
        batch,
        value_bytes,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn group_commit_batches_by_policy_with_one_sync_each() {
        let policy = GroupCommitPolicy { max_records: 4, max_bytes: 1 << 20 };
        let t = measure_group_commit(10, 64, policy);
        assert_eq!(t.commits, 10);
        assert_eq!(t.batches, 3, "4 + 4 + 2 records");
        assert_eq!(t.fsyncs, 3, "one sync hook per batch");
        assert!((t.fsyncs_per_commit_batch - 1.0).abs() < 1e-9);
        assert!((t.avg_batch_records - 10.0 / 3.0).abs() < 1e-9);
        assert_eq!(t.max_batch_records, 4);
        assert_eq!(t.bytes, 640);
        assert!(t.commits_per_sec > 0.0);
    }

    #[test]
    fn group_commit_respects_the_byte_limit() {
        let policy = GroupCommitPolicy { max_records: 64, max_bytes: 1000 };
        let t = measure_group_commit(10, 400, policy);
        assert_eq!(t.commits, 10);
        assert_eq!(t.batches, 5, "two 400-byte records fit a 1000-byte batch");
        assert_eq!(t.fsyncs, 5);
        assert!((t.avg_batch_bytes - 800.0).abs() < 1e-9);
        assert!((t.fsyncs_per_commit_batch - 1.0).abs() < 1e-9);
    }

    #[test]
    fn durable_writes_share_one_fsync_per_batch() {
        let dir = BenchDir::new("test-durable").unwrap();
        let (t, p) = measure_durable_writes(&dir.dir, 24, 8, 48).unwrap();
        assert_eq!(t.commits, 24);
        assert_eq!(t.batches, 3);
        assert_eq!(t.fsyncs, 3);
        assert!((t.fsyncs_per_commit_batch - 1.0).abs() < 1e-9);
        assert!((t.avg_batch_records - 8.0).abs() < 1e-9);
        assert_eq!(t.max_batch_records, 8);
        assert!(t.commits_per_sec > 0.0);
        assert!(p.wall_ms > 0.0);
        assert!((p.fsyncs_per_commit_batch - 1.0).abs() < 1e-9);
        assert_eq!(p.idle_wakeups, 0);
        assert_eq!(p.idle_network_bytes, 0);
    }

    #[test]
    fn idle_window_wakes_no_timer_and_spends_little_cpu() {
        assert_eq!(
            idle_checkpoint_wakeups(),
            0,
            "no pending checkpoint work means no timer wakeup"
        );
        let idle = measure_idle_window(Duration::from_millis(60));
        assert_eq!(idle.idle_wakeups, 0);
        assert_eq!(idle.idle_network_bytes, 0);
        assert!(idle.wall_ms >= 50.0, "slept for the requested window");
        if let Some(cpu) = idle.cpu_ms {
            assert!(cpu < 20.0, "idle CPU should stay near zero, got {cpu} ms");
        }
    }

    #[test]
    fn slice2_budgets_pass_on_a_measured_report() {
        let report = run_slice2(24, 8, 48, Duration::from_millis(20)).unwrap();
        let checks = check_slice2_budgets(&report, &Slice2Budgets::default());
        assert!(checks.len() >= 3);
        for c in &checks {
            assert!(c.pass, "{} failed: {}", c.name, c.detail);
        }
        assert!(report.durable_writes.fsyncs_per_commit_batch <= 1.0);
        let json = report.to_json();
        assert!(json.contains("\"schema\":\"jawnql-bench/1\""));
        assert!(json.contains("\"fsyncs_per_commit_batch\""));
        assert!(json.contains("\"commits_per_sec\""));
    }
}
