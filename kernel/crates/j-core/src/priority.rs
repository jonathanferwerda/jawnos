//! The J priority number (JPN) and priority-based CPU load.
//!
//! Every thread carries a JPN 0–99: the tens digit is a band (lower number =
//! more urgent) and the units digit is the grade inside the band (0 highest,
//! 9 lowest). The same numbering is the contract between the J kernel
//! scheduler and the JawnOS userland mapping (`docs/j-kernel.md` section 6).
//!
//! This module is pure arithmetic: bands, weights, touch leases, weighted CPU
//! load and the bottom-up shedding rule. The scheduler in `sched.rs` applies
//! it; `selftest.rs` pins it.

/// Largest valid JPN.
pub const MAX_PRIORITY: u8 = 99;

/// Mechanism / real-time band (00–09).
pub const BAND_RT: u8 = 0;
/// Touch band: the process the user is touching or waiting on (10–19).
pub const BAND_TOUCH: u8 = 1;
/// Visible band: on-screen or audible response (20–29).
pub const BAND_VISIBLE: u8 = 2;
/// House band: core house services (30–39).
pub const BAND_HOUSE: u8 = 3;
/// Agents band: background workers (40–49).
pub const BAND_AGENT: u8 = 4;
/// Batch band: builds, tests, index rebuilds (50–59).
pub const BAND_BATCH: u8 = 5;
/// Idle band: opportunistic work in spare CPU (60–69).
pub const BAND_IDLE: u8 = 6;
/// Deferred band: parked work that runs only when promoted (70–79).
pub const BAND_DEFERRED: u8 = 7;

/// Kernel mechanism (00).
pub const PRIO_KERNEL: u8 = 0;
/// Real-time media service, e.g. audio/video DMA while playing (05).
pub const PRIO_MEDIA_RT: u8 = 5;
/// The user-touched target (10).
pub const PRIO_TOUCH: u8 = 10;
/// Focused app / visible response (20).
pub const PRIO_VISIBLE: u8 = 20;
/// House service (30).
pub const PRIO_HOUSE: u8 = 30;
/// Agent worker (40).
pub const PRIO_AGENT: u8 = 40;
/// Batch worker (50).
pub const PRIO_BATCH: u8 = 50;
/// Idle work (60).
pub const PRIO_IDLE: u8 = 60;
/// Deferred work (70).
pub const PRIO_DEFERRED: u8 = 70;

/// Base weight per band, grade 0. A house thread (1024) is the load unit.
const BAND_WEIGHTS: [u32; 8] = [16_384, 4096, 2048, 1024, 256, 64, 16, 4];

/// Weight of one normal (house, grade 0) thread; `LOAD_UNIT` weight = 1.0 load.
pub const LOAD_UNIT: u64 = 1024;

/// Touch lease lifetime in timer ticks (2 s at the 100 Hz kernel timer).
pub const TOUCH_LEASE_TICKS: u64 = 200;

/// True for the real-time/mechanism band (00–09).
pub fn is_rt(priority: u8) -> bool {
	band(priority) == BAND_RT
}

/// The band (tens digit) of a JPN, clamped to the valid range.
pub fn band(priority: u8) -> u8 {
	clamp(priority) / 10
}

/// The grade (units digit) of a JPN, clamped to the valid range.
pub fn grade(priority: u8) -> u8 {
	clamp(priority) % 10
}

/// Clamp a raw value into 0..=MAX_PRIORITY.
pub fn clamp(priority: u8) -> u8 {
	if priority > MAX_PRIORITY {
		MAX_PRIORITY
	}
	else {
		priority
	}
}

/// Scheduler weight of a JPN: `base(band) × (10 − grade) / 10`, at least 1.
pub fn weight(priority: u8) -> u32 {
	let p = clamp(priority);
	let b = band(p) as usize;
	let base = if b < BAND_WEIGHTS.len() { BAND_WEIGHTS[b] } else { 1 };
	let scaled = base * (10 - grade(p) as u32) / 10;
	if scaled == 0 {
		1
	}
	else {
		scaled
	}
}

/// Name of the band, for the console, Process Monitor and docs.
pub fn band_name(priority: u8) -> &'static str {
	match band(priority) {
		BAND_RT => "mechanism",
		BAND_TOUCH => "touch",
		BAND_VISIBLE => "visible",
		BAND_HOUSE => "house",
		BAND_AGENT => "agents",
		BAND_BATCH => "batch",
		BAND_IDLE => "idle",
		BAND_DEFERRED => "deferred",
		_ => "reserved",
	}
}

/// A time-limited touch lease that can only raise a thread's priority (make
/// its number smaller). The kernel expires it on the timer tick.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct TouchLease {
	active: bool,
	priority: u8,
	expires_tick: u64,
}

impl TouchLease {
	/// No lease.
	pub const NONE: TouchLease = TouchLease { active: false, priority: MAX_PRIORITY, expires_tick: 0 };

	/// Grant or renew a lease at `priority` for `duration` ticks from `now`.
	pub fn grant(&mut self, priority: u8, now: u64, duration: u64) {
		self.active = true;
		self.priority = clamp(priority);
		self.expires_tick = now.saturating_add(duration);
	}

	/// Expire the lease at `now`. Returns true when this tick did the expiry.
	pub fn expire(&mut self, now: u64) -> bool {
		if self.active && now >= self.expires_tick {
			self.active = false;
			true
		}
		else {
			false
		}
	}

	/// True while the lease is still live.
	pub fn is_active(&self, now: u64) -> bool {
		self.active && now < self.expires_tick
	}

	/// The priority in force: the lower number of the base and a live lease.
	pub fn effective(&self, base: u8, now: u64) -> u8 {
		if self.is_active(now) && self.priority < base {
			self.priority
		}
		else {
			base
		}
	}

	/// The lease's priority (when active).
	pub fn priority(&self) -> u8 {
		self.priority
	}

	/// The tick the lease expires at.
	pub fn expires_tick(&self) -> u64 {
		self.expires_tick
	}
}

/// A weighted CPU-load snapshot: total weight and weight per band.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LoadSnapshot {
	/// Sum of the weights of the runnable threads.
	pub total_weight: u64,
	/// Weight per band 0..=9.
	pub band_weight: [u64; 10],
}

impl LoadSnapshot {
	/// An empty load.
	pub const EMPTY: LoadSnapshot = LoadSnapshot { total_weight: 0, band_weight: [0; 10] };

	/// Add a runnable thread at `priority` to the snapshot.
	pub fn add(&mut self, priority: u8) {
		let w = weight(priority) as u64;
		self.total_weight += w;
		self.band_weight[band(priority) as usize] += w;
	}

	/// Weighted load in thousandths of one house thread (1000 = load 1.0 on
	/// one CPU).
	pub fn load_milli(&self) -> u64 {
		self.total_weight * 1000 / LOAD_UNIT
	}

	/// Weight of the interactive demand: Touch + Visible + House (bands 1–3).
	pub fn interactive_weight(&self) -> u64 {
		self.band_weight[BAND_TOUCH as usize]
			+ self.band_weight[BAND_VISIBLE as usize]
			+ self.band_weight[BAND_HOUSE as usize]
	}

	/// Weight of the background demand: Agents and below (bands 4–7).
	pub fn background_weight(&self) -> u64 {
		self.band_weight[BAND_AGENT as usize]
			+ self.band_weight[BAND_BATCH as usize]
			+ self.band_weight[BAND_IDLE as usize]
			+ self.band_weight[BAND_DEFERRED as usize]
	}
}

/// Capacity weight of `cpus` CPUs (one house thread per CPU).
pub fn capacity_weight(cpus: u64) -> u64 {
	cpus.max(1) * LOAD_UNIT
}

/// Bottom-up shedding: true when a runnable thread in `candidate_band` must
/// wait because interactive demand (Touch + Visible + House) fills the box.
/// RT, Touch, Visible and House are never shed; Agents, Batch, Idle and
/// Deferred are shed in that order as interactive demand rises.
pub fn should_shed(interactive_weight: u64, capacity: u64, candidate_band: u8) -> bool {
	if candidate_band < BAND_AGENT {
		return false;
	}
	let cap = capacity.max(1);
	if interactive_weight >= cap {
		candidate_band >= BAND_AGENT
	}
	else if interactive_weight >= cap * 3 / 4 {
		candidate_band >= BAND_BATCH
	}
	else if interactive_weight >= cap / 2 {
		candidate_band >= BAND_IDLE
	}
	else if interactive_weight >= cap / 4 {
		candidate_band >= BAND_DEFERRED
	}
	else {
		false
	}
}
