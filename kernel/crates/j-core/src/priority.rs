//! The J priority number (JPN) and priority-based CPU load.
//!
//! Every thread carries a JPN 0–99: the tens digit is a band (lower number =
//! more urgent) and the units digit is the grade inside the band (0 highest,
//! 9 lowest). The same numbering is the contract between the J kernel
//! scheduler and the JawnOS userland mapping (`docs/j-kernel.md` section 6,
//! `lib/JawnOS/Platform/Process.pm`).
//!
//! This module is pure arithmetic: bands, weights, touch leases, priority
//! authority, weighted CPU load, the load-query text and the bottom-up
//! shedding rule. The scheduler in `sched.rs` applies it; `selftest.rs` and
//! the unit tests below pin it.
use core::fmt::Write;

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
pub const BAND_WEIGHTS: [u32; 8] = [16_384, 4096, 2048, 1024, 256, 64, 16, 4];

/// Weight of one normal (house, grade 0) thread; `LOAD_UNIT` weight = 1.0 load.
pub const LOAD_UNIT: u64 = 1024;

/// Touch lease lifetime in timer ticks (2 s at the 100 Hz kernel timer).
pub const TOUCH_LEASE_TICKS: u64 = 200;

/// Linear decay after a touch lease expires, in timer ticks (1 s at 100 Hz).
/// The same numbers as `$JPN_DECAY_MS` in `lib/JawnOS/Platform/Process.pm`.
pub const DECAY_TICKS: u64 = 100;

/// Capability bit for `PRIORITY_GRANT`: only the input/compositor service and
/// the session manager hold it, and only they may raise a thread or grant a
/// touch lease (`docs/j-kernel.md` section 6).
pub const CAP_PRIORITY_GRANT: u32 = 0x0001_0000;

/// Why a priority request was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PriorityError {
	/// The caller does not hold `PRIORITY_GRANT` and tried to raise itself.
	NoCapability,
	/// The requested JPN is above 99, or a lease left the touch band.
	OutOfRange,
	/// The thread slot does not exist.
	NotFound,
}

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
/// The same formula as `jpn_band_weight` in `Platform/Process.pm`.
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

/// The touch-band JPN a touched process of `base` is raised to: JPN 10–19,
/// derived from the base band so a higher base stays higher inside Touch.
/// Real-time (00–09) stays where it is. Mirrors `jpn_touch_raise` in
/// `Platform/Process.pm`.
pub fn touch_raise(base: u8) -> u8 {
	let base = clamp(base);
	if base < 10 {
		return base;
	}
	let raised = 10 + (base as u16 * 10 / 100) as u8;
	if raised > 19 {
		19
	}
	else {
		raised
	}
}

/// Priority authority check for `j_sched_set_priority`:
///
/// - a `PRIORITY_GRANT` holder may set any valid JPN 0–99;
/// - a process without it may lower its own priority (a numerically larger
///   JPN) or keep it, but may never raise itself (a smaller JPN).
///
/// Returns the accepted JPN or the refusal.
pub fn check_priority_request(caps: u32, current_base: u8, requested: u8) -> Result<u8, PriorityError> {
	if requested > MAX_PRIORITY {
		return Err(PriorityError::OutOfRange);
	}
	if caps & CAP_PRIORITY_GRANT != 0 {
		return Ok(requested);
	}
	if requested < clamp(current_base) {
		return Err(PriorityError::NoCapability);
	}
	Ok(requested)
}

/// A time-limited touch lease that can only raise a thread's priority (make
/// its number smaller). The kernel expires it on the timer tick and then
/// decays it linearly back to the base JPN over `DECAY_TICKS`, the same curve
/// `jpn_touch_lease_state` uses in `Platform/Process.pm`.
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

	/// The priority in force: the lease priority while live, then a linear
	/// decay back toward `base` over `DECAY_TICKS`, then `base`. A lease never
	/// lowers a thread.
	pub fn effective(&self, base: u8, now: u64) -> u8 {
		let base = clamp(base);
		if self.priority >= base {
			return base;
		}
		if now < self.expires_tick {
			return self.priority;
		}
		let decay_end = self.expires_tick.saturating_add(DECAY_TICKS);
		if DECAY_TICKS > 0 && now < decay_end {
			let elapsed = now - self.expires_tick;
			let gap = (base - self.priority) as u64;
			let moved = gap * elapsed / DECAY_TICKS;
			let p = (self.priority as u64 + moved) as u8;
			return if p >= base { base } else { p };
		}
		base
	}

	/// The lease's priority (when active).
	pub fn priority(&self) -> u8 {
		self.priority
	}

	/// The tick the lease expires at.
	pub fn expires_tick(&self) -> u64 {
		self.expires_tick
	}

	/// The tick the decay finishes at (`expires_tick + DECAY_TICKS`).
	pub fn decay_end_tick(&self) -> u64 {
		self.expires_tick.saturating_add(DECAY_TICKS)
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
/// RT, Touch, Visible and House are never shed; Deferred, Idle, Batch and
/// Agents are shed in that order (the least urgent first) as interactive
/// demand rises.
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

/// Write the proc-like weighted-load query for Process Monitor and the kernel
/// console: one summary line (total weight, load in thousandths of one house
/// thread, CPU capacity and interactive/background split) and one line per
/// band with its weighted share.
pub fn write_load_query(load: &LoadSnapshot, cpus: u64, out: &mut dyn Write) -> core::fmt::Result {
	let cap = capacity_weight(cpus);
	write!(
		out,
		"J: load total={} load_milli={} cpus={} interactive={} background={}",
		load.total_weight,
		load.load_milli(),
		cpus.max(1),
		load.interactive_weight(),
		load.background_weight()
	)?;
	for b in 0..8usize {
		let band_weight = load.band_weight[b];
		let share_milli = if cap > 0 { band_weight * 1000 / cap } else { 0 };
		write!(
			out,
			"\nJ: load band={:02} name={} weight={} share_milli={}",
			(b * 10) as u8,
			band_name((b * 10) as u8),
			band_weight,
			share_milli
		)?;
	}
	Ok(())
}

/// `j_sched_set_priority` policy: decide a request without a scheduler (a pure
/// entry the syscall layer can call after resolving the target's base JPN).
pub fn sys_sched_set_priority(caps: u32, current_base: u8, requested: u8) -> Result<u8, PriorityError> {
	check_priority_request(caps, current_base, requested)
}

/// The slice-9 priority-policy selftest, run by `selftest.rs` in QEMU and by
/// the host unit tests below.
pub fn selftest_policy() -> Result<(), &'static str> {
	if weight(PRIO_KERNEL) != 16_384 || weight(0) != 16_384 {
		return Err("rt weight");
	}
	if weight(PRIO_TOUCH) != 4096 {
		return Err("touch weight");
	}
	if weight(PRIO_VISIBLE) != 2048 {
		return Err("visible weight");
	}
	if weight(PRIO_HOUSE) != 1024 {
		return Err("house weight");
	}
	if weight(PRIO_AGENT) != 256 {
		return Err("agent weight");
	}
	if weight(PRIO_BATCH) != 64 {
		return Err("batch weight");
	}
	if weight(PRIO_IDLE) != 16 {
		return Err("idle weight");
	}
	if weight(PRIO_DEFERRED) != 4 {
		return Err("deferred weight");
	}
	if weight(5) != 16_384 * 5 / 10 || weight(35) != 1024 * 5 / 10 || weight(45) != 256 * 5 / 10 {
		return Err("weight grade");
	}
	if weight(99) != 1 {
		return Err("reserved floor");
	}
	for band_index in 0..8u8 {
		let mut last = u32::MAX;
		for grade in 0..10u8 {
			let w = weight(band_index * 10 + grade);
			if w > last {
				return Err("weight not non-increasing inside a band");
			}
			last = w;
		}
	}	if band(25) != BAND_VISIBLE || grade(25) != 5 {
		return Err("band/grade");
	}
	if band_name(10) != "touch" || band_name(30) != "house" || band_name(70) != "deferred" || band_name(85) != "reserved" {
		return Err("band_name");
	}
	if !is_rt(5) || is_rt(10) {
		return Err("is_rt");
	}
	if touch_raise(30) != 13 || touch_raise(68) != 16 || touch_raise(75) != 17 || touch_raise(5) != 5 || touch_raise(99) != 19 {
		return Err("touch_raise");
	}
	if band(touch_raise(30)) != BAND_TOUCH || band(touch_raise(PRIO_HOUSE)) != BAND_TOUCH {
		return Err("touch_raise band");
	}

	// Touch lease: 2 s live, then a 1 s linear decay back to the base JPN.
	let mut lease = TouchLease::NONE;
	if lease.effective(PRIO_AGENT, 0) != PRIO_AGENT {
		return Err("no lease lowers");
	}
	lease.grant(PRIO_TOUCH, 0, TOUCH_LEASE_TICKS);
	if lease.effective(PRIO_AGENT, 0) != PRIO_TOUCH {
		return Err("lease grant");
	}
	if lease.effective(PRIO_AGENT, 199) != PRIO_TOUCH {
		return Err("lease early expiry");
	}
	if !lease.is_active(199) {
		return Err("lease inactive early");
	}
	if !lease.expire(200) {
		return Err("lease did not expire");
	}
	if lease.expire(201) {
		return Err("lease expired twice");
	}
	if lease.is_active(200) {
		return Err("lease active past expiry");
	}
	if lease.effective(PRIO_AGENT, 200) != PRIO_TOUCH {
		return Err("decay start");
	}
	if lease.effective(PRIO_AGENT, 250) != 25 {
		return Err("decay midpoint");
	}
	if lease.effective(PRIO_AGENT, 299) != 39 {
		return Err("decay near end");
	}
	if lease.effective(PRIO_AGENT, 300) != PRIO_AGENT {
		return Err("decay end");
	}
	if lease.decay_end_tick() != 300 {
		return Err("decay end tick");
	}
	let mut low = TouchLease::NONE;
	low.grant(PRIO_AGENT, 0, TOUCH_LEASE_TICKS);
	if low.effective(PRIO_HOUSE, 10) != PRIO_HOUSE {
		return Err("lease lowers house");
	}

	// Priority authority: PRIORITY_GRANT may raise; a process may lower itself.
	if check_priority_request(0, PRIO_AGENT, PRIO_TOUCH) != Err(PriorityError::NoCapability) {
		return Err("self raise allowed");
	}
	if check_priority_request(0, PRIO_AGENT, PRIO_BATCH) != Ok(PRIO_BATCH) {
		return Err("self lower refused");
	}
	if check_priority_request(0, PRIO_AGENT, PRIO_AGENT) != Ok(PRIO_AGENT) {
		return Err("self keep refused");
	}
	if check_priority_request(CAP_PRIORITY_GRANT, PRIO_AGENT, PRIO_TOUCH) != Ok(PRIO_TOUCH) {
		return Err("grant raise refused");
	}
	if check_priority_request(CAP_PRIORITY_GRANT, PRIO_AGENT, 100) != Err(PriorityError::OutOfRange) {
		return Err("out of range accepted");
	}
	if sys_sched_set_priority(0, PRIO_AGENT, PRIO_TOUCH) != Err(PriorityError::NoCapability) {
		return Err("syscall self raise");
	}

	// Weighted load and per-band snapshot.
	let mut snap = LoadSnapshot::EMPTY;
	snap.add(PRIO_TOUCH);
	snap.add(PRIO_HOUSE);
	snap.add(PRIO_AGENT);
	if snap.total_weight != 4096 + 1024 + 256 {
		return Err("load total");
	}
	if snap.band_weight[BAND_TOUCH as usize] != 4096 || snap.band_weight[BAND_HOUSE as usize] != 1024 {
		return Err("load per band");
	}
	if snap.interactive_weight() != 4096 + 1024 {
		return Err("load interactive");
	}
	if snap.background_weight() != 256 {
		return Err("load background");
	}
	if snap.load_milli() != 5376 * 1000 / LOAD_UNIT {
		return Err("load milli");
	}
	if capacity_weight(1) != 1024 || capacity_weight(2) != 2048 || capacity_weight(0) != 1024 {
		return Err("capacity");
	}

	// Bottom-up shedding order: Deferred, Idle, Batch, then Agents.
	let cap = capacity_weight(1);
	if !should_shed(1024, cap, BAND_AGENT)
		|| !should_shed(1024, cap, BAND_BATCH)
		|| !should_shed(1024, cap, BAND_IDLE)
		|| !should_shed(1024, cap, BAND_DEFERRED)
		|| should_shed(1024, cap, BAND_HOUSE)
		|| should_shed(1024, cap, BAND_VISIBLE)
		|| should_shed(1024, cap, BAND_TOUCH)
		|| should_shed(1024, cap, BAND_RT)
	{
		return Err("shed at full");
	}
	if should_shed(768, cap, BAND_AGENT) || !should_shed(768, cap, BAND_BATCH)
		|| !should_shed(768, cap, BAND_DEFERRED) || should_shed(768, cap, BAND_HOUSE)
	{
		return Err("shed at 3/4");
	}
	if should_shed(512, cap, BAND_BATCH) || !should_shed(512, cap, BAND_IDLE)
		|| !should_shed(512, cap, BAND_DEFERRED) || should_shed(512, cap, BAND_VISIBLE)
	{
		return Err("shed at 1/2");
	}
	if should_shed(256, cap, BAND_IDLE) || !should_shed(256, cap, BAND_DEFERRED)
		|| should_shed(256, cap, BAND_BATCH) || should_shed(256, cap, BAND_HOUSE)
	{
		return Err("shed at 1/4");
	}
	if should_shed(0, cap, BAND_DEFERRED) || should_shed(0, cap, BAND_IDLE) {
		return Err("shed while idle");
	}

	// The proc-like load query text.
	let mut buf = [0u8; 512];
	let mut out = Buf::new(&mut buf);
	if write_load_query(&snap, 1, &mut out).is_err() {
		return Err("load query write");
	}
	let text = core::str::from_utf8(out.as_bytes()).map_err(|_| "load query utf8")?;
	if !text.contains("J: load total=5376 load_milli=5250 cpus=1 interactive=5120 background=256") {
		return Err("load query summary");
	}
	if !text.contains("J: load band=10 name=touch weight=4096 share_milli=4000") {
		return Err("load query touch band");
	}
	if !text.contains("J: load band=30 name=house weight=1024 share_milli=1000") {
		return Err("load query house band");
	}
	if !text.contains("J: load band=40 name=agents weight=256 share_milli=250") {
		return Err("load query agents band");
	}
	Ok(())
}

/// A fixed byte buffer implementing `core::fmt::Write` for the kernel console
/// query and the host tests.
pub struct Buf<'a> {
	buf: &'a mut [u8],
	len: usize,
}

impl<'a> Buf<'a> {
	/// Wrap a caller-owned buffer.
	pub fn new(buf: &'a mut [u8]) -> Buf<'a> {
		Buf { buf, len: 0 }
	}

	/// Bytes written so far.
	pub fn as_bytes(&self) -> &[u8] {
		&self.buf[..self.len]
	}

	/// Number of bytes written so far.
	pub fn len(&self) -> usize {
		self.len
	}

	/// True when nothing was written.
	pub fn is_empty(&self) -> bool {
		self.len == 0
	}
}

impl<'a> Write for Buf<'a> {
	fn write_str(&mut self, s: &str) -> core::fmt::Result {
		let bytes = s.as_bytes();
		if self.len + bytes.len() > self.buf.len() {
			return Err(core::fmt::Error);
		}
		self.buf[self.len..self.len + bytes.len()].copy_from_slice(bytes);
		self.len += bytes.len();
		Ok(())
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn band_table_matches_the_design_and_userland_mapping() {
		assert_eq!(BAND_WEIGHTS, [16_384, 4096, 2048, 1024, 256, 64, 16, 4]);
		let expected = [
			(0u8, 16_384u32, "mechanism"),
			(10, 4096, "touch"),
			(20, 2048, "visible"),
			(30, 1024, "house"),
			(40, 256, "agents"),
			(50, 64, "batch"),
			(60, 16, "idle"),
			(70, 4, "deferred"),
		];
		for (jpn, w, name) in expected {
			assert_eq!(weight(jpn), w, "weight for {jpn}");
			assert_eq!(band(jpn), jpn / 10, "band for {jpn}");
			assert_eq!(grade(jpn), 0, "grade for {jpn}");
			assert_eq!(band_name(jpn), name, "name for {jpn}");
		}
		assert_eq!(weight(99), 1);
		assert_eq!(weight(85), 1);
		// base * (10 - grade) / 10
		assert_eq!(weight(5), 16_384 * 5 / 10);
		assert_eq!(weight(35), 1024 * 5 / 10);
		assert_eq!(weight(45), 256 * 5 / 10);
		assert_eq!(weight(59), 64 * 1 / 10);
		for band_index in 0..8u8 {
			let mut last = u32::MAX;
			for grade in 0..10u8 {
				let jpn = band_index * 10 + grade;
				let w = weight(jpn);
				assert!(w <= last, "weight must be non-increasing inside band at {jpn}");
				last = w;
			}
		}
	}

	#[test]
	fn touch_raise_stays_in_the_touch_band() {
		assert_eq!(touch_raise(5), 5);
		assert_eq!(touch_raise(30), 13);
		assert_eq!(touch_raise(35), 13);
		assert_eq!(touch_raise(40), 14);
		assert_eq!(touch_raise(50), 15);
		assert_eq!(touch_raise(68), 16);
		assert_eq!(touch_raise(70), 17);
		assert_eq!(touch_raise(99), 19);
		for base in 10..=99u8 {
			let r = touch_raise(base);
			assert!((10..=19).contains(&r), "raise {base} -> {r}");
		}
	}

	#[test]
	fn touch_lease_raises_then_decays_linearly() {
		let mut lease = TouchLease::NONE;
		assert_eq!(lease.effective(PRIO_AGENT, 0), PRIO_AGENT);
		lease.grant(PRIO_TOUCH, 0, TOUCH_LEASE_TICKS);
		assert_eq!(lease.expires_tick(), 200);
		assert_eq!(lease.decay_end_tick(), 300);
		assert_eq!(lease.effective(PRIO_AGENT, 0), PRIO_TOUCH);
		assert_eq!(lease.effective(PRIO_AGENT, 199), PRIO_TOUCH);
		assert!(lease.is_active(199));
		assert!(lease.expire(200));
		assert!(!lease.expire(201));
		assert!(!lease.is_active(200));
		assert_eq!(lease.effective(PRIO_AGENT, 200), PRIO_TOUCH);
		assert_eq!(lease.effective(PRIO_AGENT, 250), 25);
		assert_eq!(lease.effective(PRIO_AGENT, 299), 39);
		assert_eq!(lease.effective(PRIO_AGENT, 300), PRIO_AGENT);
		// A lease never lowers a higher base.
		let mut low = TouchLease::NONE;
		low.grant(PRIO_AGENT, 0, TOUCH_LEASE_TICKS);
		assert_eq!(low.effective(PRIO_HOUSE, 10), PRIO_HOUSE);
	}

	#[test]
	fn priority_grant_authority_rules() {
		assert_eq!(check_priority_request(0, PRIO_AGENT, PRIO_TOUCH), Err(PriorityError::NoCapability));
		assert_eq!(check_priority_request(0, PRIO_AGENT, PRIO_BATCH), Ok(PRIO_BATCH));
		assert_eq!(check_priority_request(0, PRIO_AGENT, PRIO_AGENT), Ok(PRIO_AGENT));
		assert_eq!(check_priority_request(CAP_PRIORITY_GRANT, PRIO_AGENT, PRIO_TOUCH), Ok(PRIO_TOUCH));
		assert_eq!(check_priority_request(CAP_PRIORITY_GRANT, PRIO_AGENT, 0), Ok(0));
		assert_eq!(check_priority_request(CAP_PRIORITY_GRANT, PRIO_AGENT, 100), Err(PriorityError::OutOfRange));
		assert_eq!(check_priority_request(0, PRIO_AGENT, 100), Err(PriorityError::OutOfRange));
		assert_eq!(sys_sched_set_priority(0, PRIO_AGENT, PRIO_TOUCH), Err(PriorityError::NoCapability));
		assert_eq!(sys_sched_set_priority(CAP_PRIORITY_GRANT, PRIO_AGENT, PRIO_TOUCH), Ok(PRIO_TOUCH));
	}

	#[test]
	fn weighted_load_snapshot_and_query() {
		let mut snap = LoadSnapshot::EMPTY;
		snap.add(PRIO_TOUCH);
		snap.add(PRIO_HOUSE);
		snap.add(PRIO_AGENT);
		assert_eq!(snap.total_weight, 4096 + 1024 + 256);
		assert_eq!(snap.band_weight[BAND_TOUCH as usize], 4096);
		assert_eq!(snap.band_weight[BAND_HOUSE as usize], 1024);
		assert_eq!(snap.band_weight[BAND_AGENT as usize], 256);
		assert_eq!(snap.interactive_weight(), 5120);
		assert_eq!(snap.background_weight(), 256);
		assert_eq!(snap.load_milli(), 5250);
		let mut buf = [0u8; 512];
		let mut out = Buf::new(&mut buf);
		write_load_query(&snap, 1, &mut out).unwrap();
		let text = core::str::from_utf8(out.as_bytes()).unwrap();
		assert!(text.starts_with("J: load total=5376 load_milli=5250 cpus=1 interactive=5120 background=256\n"));
		assert!(text.contains("J: load band=00 name=mechanism weight=0 share_milli=0"));
		assert!(text.contains("J: load band=10 name=touch weight=4096 share_milli=4000"));
		assert!(text.contains("J: load band=30 name=house weight=1024 share_milli=1000"));
		assert!(text.contains("J: load band=40 name=agents weight=256 share_milli=250"));
		// Two CPUs halve the share.
		let mut out2 = Buf::new(&mut buf);
		write_load_query(&snap, 2, &mut out2).unwrap();
		let text2 = core::str::from_utf8(out2.as_bytes()).unwrap();
		assert!(text2.contains("cpus=2 interactive=5120"));
		assert!(text2.contains("name=touch weight=4096 share_milli=2000"));
	}

	#[test]
	fn shedding_is_bottom_up() {
		let cap = capacity_weight(1);
		assert_eq!(cap, 1024);
		for (interactive, shed_from) in [(1024u64, BAND_AGENT), (768, BAND_BATCH), (512, BAND_IDLE), (256, BAND_DEFERRED)] {
			for b in BAND_RT..=BAND_DEFERRED {
				let expected = b >= shed_from;
				assert_eq!(should_shed(interactive, cap, b), expected, "interactive={interactive} band={b}");
			}
		}
		for b in BAND_RT..=BAND_DEFERRED {
			assert!(!should_shed(0, cap, b), "idle box sheds {b}");
		}
		// Deferred sheds at the lowest threshold, then Idle, Batch, Agents.
		let mut order = alloc_order();
		for b in [BAND_AGENT, BAND_BATCH, BAND_IDLE, BAND_DEFERRED] {
			order[b as usize] = [256, 512, 768, 1024].iter().position(|w| should_shed(*w, cap, b)).unwrap() as u8;
		}
		assert!(order[BAND_DEFERRED as usize] < order[BAND_IDLE as usize]);
		assert!(order[BAND_IDLE as usize] < order[BAND_BATCH as usize]);
		assert!(order[BAND_BATCH as usize] < order[BAND_AGENT as usize]);
	}

	fn alloc_order() -> [u8; 8] {
		[0; 8]
	}

	#[test]
	fn selftest_policy_passes() {
		assert_eq!(selftest_policy(), Ok(()));
	}
}
