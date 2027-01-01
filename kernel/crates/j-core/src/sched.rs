//! A minimal preemptive thread scheduler over the J priority number (JPN).
//!
//! `Thread` is one schedulable context; `Sched` owns a fixed table of them and
//! a weighted-fair run picker:
//!
//! - bands 00–09 (RT/mechanism) run ahead of all weighted work, round-robin by
//!   the same virtual-runtime credit;
//! - bands 10+ share CPU by `priority::weight`, tracked with a weighted
//!   virtual runtime so a band-10 Touch thread receives 4× a band-30 House
//!   thread and 16× a band-40 agent;
//! - `priority::should_shed` withholds Agents/Batch/Idle/Deferred while
//!   interactive demand fills the CPU, bottom-up;
//! - a `TouchLease` can raise a thread to Touch only until its deadline, which
//!   the timer tick expires.
//!
//! Context switches happen in the timer interrupt (`arch.rs`): the ISR saves
//! the full register frame on the current thread's stack, calls `on_tick`, and
//! resumes the returned frame pointer. A spawned thread starts on its own
//! `.bss` stack through `j_thread_trampoline`.
use crate::priority::{self, LoadSnapshot, TouchLease};
use core::cell::UnsafeCell;
use core::ptr;

/// Threads the table can describe (main + workers + test threads).
pub const MAX_THREADS: usize = 12;
/// Stack bytes per thread.
pub const STACK_SIZE: usize = 16 * 1024;
/// Timer ticks per second (PIT channel 0 at 100 Hz).
pub const TICK_HZ: u64 = 100;
/// Virtual-runtime credit per tick at one LOAD_UNIT of weight.
const TICK_CREDIT: u64 = 1000;
/// Control-register selector we build new thread frames with: the live code
/// selector (slice 1 keeps the firmware GDT rather than loading its own).
fn kernel_cs() -> u64 {
	j_hal::x86::current_cs() as u64
}
/// Initial RFLAGS: reserved bit 1 set, interrupt flag (IF) set.
const INITIAL_RFLAGS: u64 = 0x202;

/// Lifecycle of a thread.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ThreadState {
	/// Slot is free.
	Empty,
	/// Runnable, waiting for a CPU.
	Ready,
	/// On a CPU right now.
	Running,
	/// Blocked until woken (or its sleep deadline passes).
	Blocked,
	/// The entry function returned; never dispatched again.
	Done,
}

/// One thread control block.
#[derive(Clone, Copy)]
pub struct Thread {
	/// Slot index (stable).
	pub id: u32,
	/// Owning process id (the process model assigns it; Slice 1 uses one).
	pub process: u32,
	/// State.
	pub state: ThreadState,
	/// Base priority from the launch role / manifest.
	pub base_priority: u8,
	/// Priority in force (base or a live touch lease).
	pub effective_priority: u8,
	/// Touch lease granted by the input/compositor/session capability.
	pub lease: TouchLease,
	/// Scheduler weight in force.
	pub weight: u32,
	/// Weighted virtual runtime (fair-share accounting).
	pub vruntime: u64,
	/// Timer ticks this thread has actually run for.
	pub cpu_ticks: u64,
	/// Entry function for a spawned thread.
	pub entry: Option<fn()>,
	/// Saved kernel stack pointer (points at the interrupt frame).
	pub saved_rsp: u64,
	/// Tick at which a Blocked thread wakes (0 = no timer wake).
	pub wake_tick: u64,
}

impl Thread {
	const fn new() -> Thread {
		Thread {
			id: 0,
			process: 0,
			state: ThreadState::Empty,
			base_priority: priority::PRIO_HOUSE,
			effective_priority: priority::PRIO_HOUSE,
			lease: TouchLease::NONE,
			weight: priority::LOAD_UNIT as u32,
			vruntime: 0,
			cpu_ticks: 0,
			entry: None,
			saved_rsp: 0,
			wake_tick: 0,
		}
	}

	/// True while the thread is runnable (Ready or Running).
	pub fn is_runnable(&self) -> bool {
		matches!(self.state, ThreadState::Ready | ThreadState::Running)
	}
}

/// The scheduler state: a fixed thread table plus the current pointer.
pub struct Sched {
	/// All thread slots.
	pub threads: [Thread; MAX_THREADS],
	/// Index of the running thread.
	pub current: usize,
	/// Timer ticks since `init_main`.
	pub now: u64,
	/// True once `init_main` has run.
	pub started: bool,
	/// Number of context switches performed.
	pub switches: u64,
	/// Last computed weighted load snapshot.
	pub load: LoadSnapshot,
	/// CPUs the capacity and shedding rule use (UP = 1).
	pub cpus: u64,
}

impl Sched {
	/// An empty scheduler.
	pub const fn new() -> Sched {
		Sched {
			threads: [Thread::new(); MAX_THREADS],
			current: 0,
			now: 0,
			started: false,
			switches: 0,
			load: LoadSnapshot::EMPTY,
			cpus: 1,
		}
	}

	/// Reset every slot.
	pub fn reset(&mut self) {
		for i in 0..MAX_THREADS {
			self.threads[i] = Thread::new();
		}
		self.current = 0;
		self.now = 0;
		self.started = false;
		self.switches = 0;
		self.load = LoadSnapshot::EMPTY;
	}

	/// Make the calling (boot) context thread 0 at `base_priority`.
	pub fn init_main(&mut self, base_priority: u8) {
		self.reset();
		let base = priority::clamp(base_priority);
		let t = &mut self.threads[0];
		t.id = 0;
		t.process = 0;
		t.state = ThreadState::Running;
		t.base_priority = base;
		t.effective_priority = base;
		t.weight = priority::weight(base);
		self.current = 0;
		self.started = true;
	}

	/// Spawn a thread at `base_priority` in `process`, returning its slot.
	pub fn spawn(&mut self, entry: fn(), base_priority: u8, process: u32) -> Option<usize> {
		for i in 1..MAX_THREADS {
			if self.threads[i].state == ThreadState::Empty {
				let base = priority::clamp(base_priority);
				let frame = build_stack_frame(i);
				let t = &mut self.threads[i];
				*t = Thread::new();
				t.id = i as u32;
				t.process = process;
				t.state = ThreadState::Ready;
				t.base_priority = base;
				t.effective_priority = base;
				t.weight = priority::weight(base);
				t.entry = Some(entry);
				t.saved_rsp = frame;
				return Some(i);
			}
		}
		None
	}

	/// Spawn a virtual thread for policy simulation: no stack frame is built
	/// and the entry is never run; only the scheduler table is populated.
	pub fn spawn_simulated(&mut self, entry: fn(), base_priority: u8, process: u32) -> Option<usize> {
		for i in 1..MAX_THREADS {
			if self.threads[i].state == ThreadState::Empty {
				let base = priority::clamp(base_priority);
				let t = &mut self.threads[i];
				*t = Thread::new();
				t.id = i as u32;
				t.process = process;
				t.state = ThreadState::Ready;
				t.base_priority = base;
				t.effective_priority = base;
				t.weight = priority::weight(base);
				t.entry = Some(entry);
				t.saved_rsp = 1;
				return Some(i);
			}
		}
		None
	}

	/// Grant a touch lease to thread `id` at `priority` for `duration` ticks.
	pub fn grant_touch(&mut self, id: usize, priority: u8, duration: u64) -> bool {
		if id >= MAX_THREADS || self.threads[id].state == ThreadState::Empty {
			return false;
		}
		let now = self.now;
		let t = &mut self.threads[id];
		t.lease.grant(priority, now, duration);
		t.effective_priority = t.lease.effective(t.base_priority, now);
		t.weight = priority::weight(t.effective_priority);
		true
	}

	/// Change a thread's base priority (e.g. it became focused or hidden).
	pub fn set_base_priority(&mut self, id: usize, priority: u8) -> bool {
		if id >= MAX_THREADS || self.threads[id].state == ThreadState::Empty {
			return false;
		}
		let now = self.now;
		let t = &mut self.threads[id];
		t.base_priority = priority::clamp(priority);
		t.effective_priority = t.lease.effective(t.base_priority, now);
		t.weight = priority::weight(t.effective_priority);
		true
	}

	/// Minimum virtual runtime among runnable threads that would actually be
	/// dispatched right now (shed threads excluded), for wake normalisation.
	fn min_eligible_vruntime(&self, exclude: usize) -> u64 {
		let snap = self.snapshot();
		let interactive = snap.interactive_weight();
		let cap = priority::capacity_weight(self.cpus);
		let mut min_vr = u64::MAX;
		for j in 0..MAX_THREADS {
			if j == exclude {
				continue;
			}
			let t = &self.threads[j];
			if !t.is_runnable() {
				continue;
			}
			let band = priority::band(t.effective_priority);
			if priority::should_shed(interactive, cap, band) {
				continue;
			}
			if t.vruntime < min_vr {
				min_vr = t.vruntime;
			}
		}
		min_vr
	}

	/// Mark a blocked thread runnable, normalising its virtual runtime to the
	/// least-entitled runnable thread so a frequent sleeper cannot hoard CPU.
	pub fn wake(&mut self, id: usize) -> bool {
		if id >= MAX_THREADS {
			return false;
		}
		if self.threads[id].state == ThreadState::Blocked || self.threads[id].state == ThreadState::Ready {
			self.threads[id].state = ThreadState::Ready;
			self.threads[id].wake_tick = 0;
			let min_vr = self.min_eligible_vruntime(id);
			if min_vr != u64::MAX {
				let floor = min_vr.saturating_add(1);
				if self.threads[id].vruntime < floor {
					self.threads[id].vruntime = floor;
				}
			}
			true
		}
		else {
			false
		}
	}

	/// Weighted load snapshot of every runnable thread.
	pub fn snapshot(&self) -> LoadSnapshot {
		let mut snap = LoadSnapshot::EMPTY;
		for t in self.threads.iter() {
			if t.is_runnable() {
				snap.add(t.effective_priority);
			}
		}
		snap
	}

	/// Mark the current thread Done.
	pub fn finish_current(&mut self) {
		let cur = self.current;
		self.threads[cur].state = ThreadState::Done;
		self.threads[cur].wake_tick = 0;
	}

	/// Block the current thread until `deadline` (a tick).
	pub fn sleep_current_until(&mut self, deadline: u64) {
		let cur = self.current;
		let d = if deadline <= self.now { self.now + 1 } else { deadline };
		self.threads[cur].wake_tick = d;
		self.threads[cur].state = ThreadState::Blocked;
	}

	/// Block the current thread with no timer wake (an IPC wait).
	pub fn block_current(&mut self) {
		let cur = self.current;
		self.threads[cur].wake_tick = 0;
		self.threads[cur].state = ThreadState::Blocked;
	}

	/// Pick the next thread to run under the JPN policy.
	pub fn pick_next(&self) -> usize {
		let snap = self.snapshot();
		let interactive = snap.interactive_weight();
		let capacity = priority::capacity_weight(self.cpus);
		let candidates = |band: u8| -> bool {
			!priority::should_shed(interactive, capacity, band)
		};
		// RT/mechanism band first: weighted fair inside the band.
		let mut best: Option<usize> = None;
		for i in 0..MAX_THREADS {
			let t = &self.threads[i];
			if !t.is_runnable() || !priority::is_rt(t.effective_priority) {
				continue;
			}
			best = Some(match best {
				None => i,
				Some(b) => {
					let bt = &self.threads[b];
					if t.vruntime < bt.vruntime
						|| (t.vruntime == bt.vruntime && (i == self.current || b != self.current))
					{
						i
					}
					else {
						b
					}
				}
			});
		}
		if best.is_some() {
			return best.unwrap_or(self.current);
		}
		// Weighted fair share across the remaining bands.
		for i in 0..MAX_THREADS {
			let t = &self.threads[i];
			if !t.is_runnable() {
				continue;
			}
			let band = priority::band(t.effective_priority);
			if !candidates(band) {
				continue;
			}
			best = Some(match best {
				None => i,
				Some(b) => {
					let bt = &self.threads[b];
					if t.vruntime < bt.vruntime
						|| (t.vruntime == bt.vruntime && (i == self.current || b != self.current))
					{
						i
					}
					else {
						b
					}
				}
			});
		}
		best.unwrap_or(self.current)
	}

	/// One timer tick: account the running thread, expire leases, wake sleepers
	/// and return the interrupt-frame pointer to resume.
	pub fn on_tick(&mut self, frame: *mut u64) -> *mut u64 {
		self.now = self.now.saturating_add(1);
		let now = self.now;
		let cur = self.current;
		let mut woke_mask: u32 = 0;
		if self.threads[cur].state == ThreadState::Running {
			self.threads[cur].cpu_ticks = self.threads[cur].cpu_ticks.saturating_add(1);
			let weight = self.threads[cur].weight.max(1) as u64;
			let credit = TICK_CREDIT.saturating_mul(priority::LOAD_UNIT) / weight;
			self.threads[cur].vruntime = self.threads[cur].vruntime.saturating_add(credit);
		}
		for i in 0..MAX_THREADS {
			let t = &mut self.threads[i];
			if t.state == ThreadState::Empty {
				continue;
			}
			t.lease.expire(now);
			let eff = t.lease.effective(t.base_priority, now);
			if eff != t.effective_priority {
				t.effective_priority = eff;
				t.weight = priority::weight(eff);
			}
			if t.state == ThreadState::Blocked && t.wake_tick != 0 && now >= t.wake_tick {
				t.state = ThreadState::Ready;
				t.wake_tick = 0;
				woke_mask |= 1 << i;
			}
		}
		if woke_mask != 0 {
			for i in 0..MAX_THREADS {
				if woke_mask & (1 << i) == 0 {
					continue;
				}
				let min_vr = self.min_eligible_vruntime(i);
				if min_vr != u64::MAX {
					let floor = min_vr.saturating_add(1);
					if self.threads[i].vruntime < floor {
						self.threads[i].vruntime = floor;
					}
				}
			}
		}
		self.load = self.snapshot();
		let next = self.pick_next();
		if next == cur {
			return frame;
		}
		if self.threads[cur].state == ThreadState::Running {
			self.threads[cur].state = ThreadState::Ready;
		}
		self.threads[cur].saved_rsp = frame as u64;
		self.current = next;
		self.threads[next].state = ThreadState::Running;
		self.switches = self.switches.saturating_add(1);
		self.threads[next].saved_rsp as *mut u64
	}
}

impl Default for Sched {
	fn default() -> Self {
		Sched::new()
	}
}

struct GlobalSched(UnsafeCell<Sched>);
unsafe impl Sync for GlobalSched {}

static SCHED_GLOBAL: GlobalSched = GlobalSched(UnsafeCell::new(Sched::new()));
static mut STACKS: [[u8; STACK_SIZE]; MAX_THREADS] = [[0; STACK_SIZE]; MAX_THREADS];

/// The one scheduler state (single CPU, interrupts disabled inside the ISR).
pub fn sched() -> &'static mut Sched {
	unsafe { &mut *SCHED_GLOBAL.0.get() }
}

/// Size of a saved kernel context frame: 15 GPRs plus the 5 qwords the
/// x86_64 CPU pushes on every interrupt (RIP, CS, RFLAGS, RSP, SS).
pub const FRAME_QWORDS: usize = 20;

/// Build a fresh interrupt frame on thread `id`'s stack that iretq's into
/// `j_thread_trampoline`. Frame layout (low to high): 15 GPRs (r15..rax),
/// RIP, CS, RFLAGS, RSP, SS (x86_64 interrupts always push RSP and SS).
fn build_stack_frame(id: usize) -> u64 {
	let base = ptr::addr_of_mut!(STACKS) as u64 + (id as u64) * (STACK_SIZE as u64);
	let stack_top = (base + STACK_SIZE as u64) & !0xF;
	let frame = stack_top - (FRAME_QWORDS as u64) * 8;
	unsafe {
		let p = frame as *mut u64;
		for i in 0..FRAME_QWORDS {
			ptr::write_volatile(p.add(i), 0);
		}
		ptr::write_volatile(p.add(15), crate::arch::trampoline_addr());
		ptr::write_volatile(p.add(16), kernel_cs());
		ptr::write_volatile(p.add(17), INITIAL_RFLAGS);
		ptr::write_volatile(p.add(18), stack_top);
		ptr::write_volatile(p.add(19), j_hal::x86::current_ss() as u64);
	}
	frame
}

/// Called by the timer ISR; returns the frame pointer to resume.
pub fn on_timer_tick(frame: *mut u64) -> *mut u64 {
	sched().on_tick(frame)
}

/// Called by the thread trampoline once a spawned thread starts.
#[no_mangle]
pub extern "C" fn j_thread_start() -> ! {
	let entry = {
		let s = sched();
		let cur = s.current;
		s.threads[cur].entry
	};
	if let Some(f) = entry {
		f();
	}
	sched().finish_current();
	loop {
		j_hal::x86::hlt();
	}
}

/// Sleep the current thread until `deadline` tick.
pub fn sleep_until(deadline: u64) {
	let cur = {
		let s = sched();
		s.sleep_current_until(deadline);
		s.current
	};
	loop {
		let state = {
			let s = sched();
			unsafe { core::ptr::read_volatile(core::ptr::addr_of!(s.threads[cur].state)) }
		};
		if state != ThreadState::Blocked {
			break;
		}
		j_hal::x86::hlt();
	}
}

/// Current timer tick.
pub fn now_tick() -> u64 {
	sched().now
}

/// Wake a thread by slot index.
pub fn wake(id: usize) -> bool {
	sched().wake(id)
}

/// Mark the current thread Done.
pub fn finish_current() {
	sched().finish_current();
}
