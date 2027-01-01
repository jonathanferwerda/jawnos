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
use core::sync::atomic::{AtomicBool, Ordering};

/// Threads the table can describe (main + workers + test threads).
pub const MAX_THREADS: usize = 12;
/// CPUs this build can schedule on (CPU 0 = BSP, CPU 1 = AP on `-smp 2`).
pub const MAX_CPUS: usize = 2;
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

/// The scheduler state: a fixed thread table plus the per-CPU current pointers.
pub struct Sched {
	/// All thread slots.
	pub threads: [Thread; MAX_THREADS],
	/// Index of the running thread on each CPU.
	pub current: [usize; MAX_CPUS],
	/// CPUs whose scheduler state is online.
	pub cpu_online: [bool; MAX_CPUS],
	/// Timer ticks since `init_main` (advanced by the BSP tick).
	pub now: u64,
	/// True once `init_main` has run.
	pub started: bool,
	/// Number of context switches performed.
	pub switches: u64,
	/// Last computed weighted load snapshot.
	pub load: LoadSnapshot,
	/// CPUs the capacity and shedding rule use (1 until an AP is online).
	pub cpus: u64,
	/// Per-CPU idle thread slot (picked only when nothing else can run).
	pub idle: [usize; MAX_CPUS],
}

const fn initial_online() -> [bool; MAX_CPUS] {
	let mut online = [false; MAX_CPUS];
	online[0] = true;
	online
}

impl Sched {
	/// An empty scheduler.
	pub const fn new() -> Sched {
		Sched {
			threads: [Thread::new(); MAX_THREADS],
			current: [0; MAX_CPUS],
			cpu_online: initial_online(),
			now: 0,
			started: false,
			switches: 0,
			load: LoadSnapshot::EMPTY,
			cpus: 1,
			idle: [MAX_THREADS; MAX_CPUS],
		}
	}

	/// Reset every slot.
	pub fn reset(&mut self) {
		for i in 0..MAX_THREADS {
			self.threads[i] = Thread::new();
		}
		self.current = [0; MAX_CPUS];
		self.cpu_online = initial_online();
		self.now = 0;
		self.started = false;
		self.switches = 0;
		self.load = LoadSnapshot::EMPTY;
		self.cpus = 1;
		self.idle = [MAX_THREADS; MAX_CPUS];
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
		self.current[0] = 0;
		self.started = true;
	}

	/// Running thread slot on CPU `cpu`.
	pub fn current_on(&self, cpu: usize) -> usize {
		self.current[if cpu < MAX_CPUS { cpu } else { 0 }]
	}

	/// True when thread `id` is `Running` on an online CPU other than `cpu`.
	fn claimed_elsewhere(&self, id: usize, cpu: usize) -> bool {
		for c in 0..MAX_CPUS {
			if c != cpu
				&& self.cpu_online[c]
				&& self.current[c] == id
				&& self.threads[id].state == ThreadState::Running
			{
				return true;
			}
		}
		false
	}

	/// Kernel (process 0) threads stay on the BSP; an AP only runs user threads
	/// (process != 0) plus its own idle thread.
	fn bsp_only_on_ap(&self, id: usize, cpu: usize) -> bool {
		cpu != 0 && self.threads[id].process == 0 && id != self.idle[cpu]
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

	/// `j_sched_set_priority`: set thread `id`'s base priority under the
	/// `PRIORITY_GRANT` rule. A holder of `CAP_PRIORITY_GRANT` may set any JPN
	/// 0–99; a process without it may only lower its own priority (a larger
	/// JPN), never raise itself. Returns the accepted JPN.
	pub fn set_priority(&mut self, caps: u32, id: usize, priority: u8) -> Result<u8, priority::PriorityError> {
		if id >= MAX_THREADS || self.threads[id].state == ThreadState::Empty {
			return Err(priority::PriorityError::NotFound);
		}
		let current = self.threads[id].base_priority;
		let accepted = priority::check_priority_request(caps, current, priority)?;
		let now = self.now;
		let t = &mut self.threads[id];
		t.base_priority = accepted;
		t.effective_priority = t.lease.effective(t.base_priority, now);
		t.weight = priority::weight(t.effective_priority);
		Ok(accepted)
	}

	/// The syscall entry `j_sched_set_priority`: same policy as
	/// `set_priority`, named for the ring-3 dispatch table.
	pub fn sys_sched_set_priority(&mut self, caps: u32, id: usize, priority: u8) -> Result<u8, priority::PriorityError> {
		self.set_priority(caps, id, priority)
	}

	/// Grant a touch lease only to a `PRIORITY_GRANT` holder, and only at a
	/// JPN inside the Touch band (10–19).
	pub fn grant_touch_with_caps(&mut self, caps: u32, id: usize, priority: u8, duration: u64) -> Result<(), priority::PriorityError> {
		if id >= MAX_THREADS || self.threads[id].state == ThreadState::Empty {
			return Err(priority::PriorityError::NotFound);
		}
		if caps & priority::CAP_PRIORITY_GRANT == 0 {
			return Err(priority::PriorityError::NoCapability);
		}
		if priority > priority::MAX_PRIORITY || priority::band(priority) != priority::BAND_TOUCH {
			return Err(priority::PriorityError::OutOfRange);
		}
		if self.grant_touch(id, priority, duration) {
			Ok(())
		}
		else {
			Err(priority::PriorityError::NotFound)
		}
	}

	/// The proc-like weighted CPU load query per band, for the kernel console
	/// and Process Monitor: the summary line plus one line per band.
	pub fn query_load(&self, out: &mut dyn core::fmt::Write) -> core::fmt::Result {
		priority::write_load_query(&self.snapshot(), self.cpus, out)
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
		let cur = self.current_on(crate::smp::this_cpu());
		self.threads[cur].state = ThreadState::Done;
		self.threads[cur].wake_tick = 0;
	}

	/// Block the current thread until `deadline` (a tick).
	pub fn sleep_current_until(&mut self, deadline: u64) {
		let cur = self.current_on(crate::smp::this_cpu());
		let d = if deadline <= self.now { self.now + 1 } else { deadline };
		self.threads[cur].wake_tick = d;
		self.threads[cur].state = ThreadState::Blocked;
	}

	/// Block the current thread with no timer wake (an IPC wait).
	pub fn block_current(&mut self) {
		let cur = self.current_on(crate::smp::this_cpu());
		self.threads[cur].wake_tick = 0;
		self.threads[cur].state = ThreadState::Blocked;
	}

	/// Pick the next thread to run on CPU 0 under the JPN policy.
	pub fn pick_next(&self) -> usize {
		self.pick_next_for(0)
	}

	/// Pick the next thread for `cpu`: skip threads already running on another
	/// online CPU and apply the JPN policy.
	pub fn pick_next_for(&self, cpu: usize) -> usize {
		let cpu = if cpu < MAX_CPUS { cpu } else { 0 };
		let cur = self.current_on(cpu);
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
			if self.claimed_elsewhere(i, cpu) || self.bsp_only_on_ap(i, cpu) {
				continue;
			}
			best = Some(match best {
				None => i,
				Some(b) => {
					let bt = &self.threads[b];
					if t.vruntime < bt.vruntime
						|| (t.vruntime == bt.vruntime && (i == cur || b != cur))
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
			return best.unwrap_or(cur);
		}
		// Weighted fair share across the remaining bands.
		for i in 0..MAX_THREADS {
			let t = &self.threads[i];
			if !t.is_runnable() || self.claimed_elsewhere(i, cpu) || self.bsp_only_on_ap(i, cpu) {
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
						|| (t.vruntime == bt.vruntime && (i == cur || b != cur))
					{
						i
					}
					else {
						b
					}
				}
			});
		}
		if best.is_none() {
			// Nothing eligible: fall back to this CPU's idle thread (shed bands
			// must not leave an AP spinning on a finished thread).
			let idle = self.idle[cpu];
			if idle < MAX_THREADS && self.threads[idle].is_runnable() && !self.claimed_elsewhere(idle, cpu) {
				best = Some(idle);
			}
		}
		best.unwrap_or(cur)
	}

	/// One timer tick on CPU 0 (the simulation entry). account the running
	/// thread, expire leases, wake sleepers and return the interrupt-frame pointer.
	pub fn on_tick(&mut self, frame: *mut u64) -> *mut u64 {
		self.on_tick_cpu(0, frame)
	}

	/// One timer tick on `cpu`: account the running thread, expire leases, wake
	/// sleepers, pick the next thread for that CPU and return the frame pointer
	/// to resume. The BSP owns wall-clock `now` (100 Hz); AP ticks still
	/// account, expire and switch using the same tick counter.
	pub fn on_tick_cpu(&mut self, cpu: usize, frame: *mut u64) -> *mut u64 {
		let cpu = if cpu < MAX_CPUS { cpu } else { 0 };
		if cpu == 0 {
			self.now = self.now.saturating_add(1);
		}
		let now = self.now;
		let cur = self.current_on(cpu);
		let mut woke_mask: u32 = 0;
		if self.threads[cur].state == ThreadState::Running {
			self.threads[cur].cpu_ticks = self.threads[cur].cpu_ticks.saturating_add(1);
			if self.threads[cur].process != 0 {
				crate::smp::note_user_tick(cpu);
			}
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
		let next = self.pick_next_for(cpu);
		if next == cur {
			return frame;
		}
		if self.threads[cur].state == ThreadState::Running {
			self.threads[cur].state = ThreadState::Ready;
		}
		self.threads[cur].saved_rsp = frame as u64;
		self.current[cpu] = next;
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

/// The one scheduler state (interrupts disabled or the spinlock held inside
/// every ISR/syscall path that touches it).
pub fn sched() -> &'static mut Sched {
	unsafe { &mut *SCHED_GLOBAL.0.get() }
}

static SCHED_LOCK: AtomicBool = AtomicBool::new(false);
static mut LOCK_IRQ: [bool; MAX_CPUS] = [false; MAX_CPUS];

/// Take the scheduler lock with interrupts disabled (every CPU's timer ISR,
/// syscall path and kernel-thread scheduler call); `unlock` restores the
/// caller's interrupt flag.
pub fn lock() {
	let cpu = crate::smp::this_cpu().min(MAX_CPUS - 1);
	let irq = j_hal::x86::interrupts_enabled();
	if irq {
		unsafe {
			j_hal::x86::cli();
		}
	}
	unsafe {
		LOCK_IRQ[cpu] = irq;
	}
	while SCHED_LOCK.compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed).is_err() {
		core::hint::spin_loop();
	}
}

/// Release the scheduler lock and restore the caller's interrupt flag.
pub fn unlock() {
	let cpu = crate::smp::this_cpu().min(MAX_CPUS - 1);
	SCHED_LOCK.store(false, Ordering::Release);
	let irq = unsafe { LOCK_IRQ[cpu] };
	if irq {
		unsafe {
			j_hal::x86::sti();
		}
	}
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

/// Called by the timer ISR on CPU 0; returns the frame pointer to resume.
pub fn on_timer_tick(frame: *mut u64) -> *mut u64 {
	sched().on_tick(frame)
}

/// Called by the timer ISR on `cpu`; returns the frame pointer to resume.
pub fn on_timer_tick_cpu(cpu: usize, frame: *mut u64) -> *mut u64 {
	sched().on_tick_cpu(cpu, frame)
}

/// Called by the thread trampoline once a spawned thread starts.
#[no_mangle]
pub extern "C" fn j_thread_start() -> ! {
	lock();
	let entry = {
		let s = sched();
		let cur = s.current_on(crate::smp::this_cpu());
		s.threads[cur].entry
	};
	unlock();
	if let Some(f) = entry {
		f();
	}
	lock();
	sched().finish_current();
	unlock();
	loop {
		j_hal::x86::hlt();
	}
}

/// Sleep the current thread until `deadline` tick.
pub fn sleep_until(deadline: u64) {
	let cpu = crate::smp::this_cpu();
	lock();
	let cur = {
		let s = sched();
		s.sleep_current_until(deadline);
		s.current_on(cpu)
	};
	unlock();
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

/// The slice-9 scheduler-policy selftest (run by `selftest.rs` in QEMU):
/// weighted fair share, RT ahead of weighted work, bottom-up shedding, the
/// touch lease raise and linear decay on the timer tick, `PRIORITY_GRANT`
/// authority for `j_sched_set_priority` and the per-band load query.
pub fn selftest_policy() -> Result<(), &'static str> {
	fn sim_ticks(s: &mut Sched, ticks: u64) {
		let mut dummy: u64 = 0;
		let frame = &mut dummy as *mut u64;
		for _ in 0..ticks {
			let _ = s.on_tick(frame);
		}
	}
	fn sim_entry() {}

	// Weighted fair share: Touch (4096) vs House (1024) = 4:1.
	let mut s = Sched::new();
	s.init_main(priority::PRIO_HOUSE);
	let touch = s
		.spawn_simulated(sim_entry, priority::PRIO_TOUCH, 1)
		.ok_or("sim spawn touch")?;
	sim_ticks(&mut s, 100);
	let main_ticks = s.threads[0].cpu_ticks;
	let touch_ticks = s.threads[touch].cpu_ticks;
	if main_ticks + touch_ticks != 100 {
		return Err("tick accounting");
	}
	if touch_ticks < 60 || main_ticks == 0 || touch_ticks <= main_ticks * 2 {
		return Err("weighted share touch/house");
	}

	// RT band runs ahead of weighted work.
	let mut s = Sched::new();
	s.init_main(priority::PRIO_HOUSE);
	let rt = s
		.spawn_simulated(sim_entry, priority::PRIO_MEDIA_RT, 1)
		.ok_or("sim spawn rt")?;
	let house = s
		.spawn_simulated(sim_entry, priority::PRIO_HOUSE, 2)
		.ok_or("sim spawn house")?;
	sim_ticks(&mut s, 20);
	if s.threads[rt].cpu_ticks < 18 {
		return Err("rt not ahead");
	}
	if s.threads[house].cpu_ticks != 0 {
		return Err("weighted thread ran during rt");
	}

	// Interactive demand sheds Agents/Batch/Idle/Deferred bottom-up.
	let mut s = Sched::new();
	s.init_main(priority::PRIO_HOUSE);
	let touch = s
		.spawn_simulated(sim_entry, priority::PRIO_TOUCH, 1)
		.ok_or("sim spawn touch")?;
	let agent = s
		.spawn_simulated(sim_entry, priority::PRIO_AGENT, 2)
		.ok_or("sim spawn agent")?;
	let batch = s
		.spawn_simulated(sim_entry, priority::PRIO_BATCH, 3)
		.ok_or("sim spawn batch")?;
	let idle = s
		.spawn_simulated(sim_entry, priority::PRIO_IDLE, 4)
		.ok_or("sim spawn idle")?;
	let deferred = s
		.spawn_simulated(sim_entry, priority::PRIO_DEFERRED, 5)
		.ok_or("sim spawn deferred")?;
	sim_ticks(&mut s, 100);
	if s.threads[touch].cpu_ticks == 0 {
		return Err("touch starved");
	}
	if s.threads[agent].cpu_ticks != 0
		|| s.threads[batch].cpu_ticks != 0
		|| s.threads[idle].cpu_ticks != 0
		|| s.threads[deferred].cpu_ticks != 0
	{
		return Err("background not shed under touch load");
	}

	// Quiet box: background gets weighted share (Agent 256 vs Batch 64).
	let mut s = Sched::new();
	s.init_main(priority::PRIO_AGENT);
	let agent2 = s
		.spawn_simulated(sim_entry, priority::PRIO_AGENT, 2)
		.ok_or("sim spawn agent2")?;
	let batch = s
		.spawn_simulated(sim_entry, priority::PRIO_BATCH, 3)
		.ok_or("sim spawn batch")?;
	sim_ticks(&mut s, 100);
	let agent_ticks = s.threads[agent2].cpu_ticks;
	let batch_ticks = s.threads[batch].cpu_ticks;
	if agent_ticks == 0 || batch_ticks == 0 || agent_ticks <= batch_ticks {
		return Err("background share");
	}

	// A touch lease raises an agent to Touch on the timer tick, then decays
	// linearly back to its base band over 100 ticks (1 s at 100 Hz).
	let mut s = Sched::new();
	s.init_main(priority::PRIO_HOUSE);
	let agent = s
		.spawn_simulated(sim_entry, priority::PRIO_AGENT, 1)
		.ok_or("sim spawn agent")?;
	if !s.grant_touch(agent, priority::PRIO_TOUCH, 10) {
		return Err("grant touch");
	}
	if s.threads[agent].effective_priority != priority::PRIO_TOUCH
		|| s.threads[agent].weight != 4096
	{
		return Err("lease raise");
	}
	sim_ticks(&mut s, 10);
	if s.threads[agent].effective_priority != priority::PRIO_TOUCH {
		return Err("lease expired early");
	}
	sim_ticks(&mut s, 50);
	if s.threads[agent].effective_priority != 25 || s.threads[agent].weight != 1024 {
		return Err("lease decay midpoint");
	}
	sim_ticks(&mut s, 50);
	if s.threads[agent].effective_priority != priority::PRIO_AGENT
		|| s.threads[agent].weight != 256
	{
		return Err("lease decay end");
	}

	// j_sched_set_priority: a process may lower itself, never raise itself;
	// the PRIORITY_GRANT holder may raise.
	let mut s = Sched::new();
	s.init_main(priority::PRIO_HOUSE);
	let worker = s
		.spawn_simulated(sim_entry, priority::PRIO_AGENT, 1)
		.ok_or("sim spawn worker")?;
	if s.set_priority(0, worker, priority::PRIO_TOUCH) != Err(priority::PriorityError::NoCapability) {
		return Err("self raise allowed");
	}
	if s.threads[worker].base_priority != priority::PRIO_AGENT {
		return Err("refused raise changed base");
	}
	if s.sys_sched_set_priority(0, worker, priority::PRIO_BATCH) != Ok(priority::PRIO_BATCH) {
		return Err("self lower refused");
	}
	if s.threads[worker].base_priority != priority::PRIO_BATCH || s.threads[worker].weight != 64 {
		return Err("self lower not applied");
	}
	if s.sys_sched_set_priority(priority::CAP_PRIORITY_GRANT, worker, priority::PRIO_TOUCH)
		!= Ok(priority::PRIO_TOUCH)
	{
		return Err("grant raise refused");
	}
	if s.threads[worker].base_priority != priority::PRIO_TOUCH || s.threads[worker].weight != 4096 {
		return Err("grant raise not applied");
	}
	if s.set_priority(priority::CAP_PRIORITY_GRANT, worker, 100) != Err(priority::PriorityError::OutOfRange) {
		return Err("out of range accepted");
	}
	if s.set_priority(priority::CAP_PRIORITY_GRANT, MAX_THREADS + 1, priority::PRIO_HOUSE)
		!= Err(priority::PriorityError::NotFound)
	{
		return Err("missing thread accepted");
	}

	// A touch lease needs PRIORITY_GRANT and must sit in the Touch band.
	if s.set_priority(priority::CAP_PRIORITY_GRANT, worker, priority::PRIO_AGENT) != Ok(priority::PRIO_AGENT) {
		return Err("reset base priority");
	}
	if s.grant_touch_with_caps(0, worker, priority::PRIO_TOUCH, 10)
		!= Err(priority::PriorityError::NoCapability)
	{
		return Err("ungranted lease accepted");
	}
	if s.grant_touch_with_caps(priority::CAP_PRIORITY_GRANT, worker, priority::PRIO_HOUSE, 10)
		!= Err(priority::PriorityError::OutOfRange)
	{
		return Err("lease outside touch band accepted");
	}
	if s.grant_touch_with_caps(priority::CAP_PRIORITY_GRANT, worker, 15, priority::TOUCH_LEASE_TICKS).is_err() {
		return Err("granted lease refused");
	}
	if s.threads[worker].effective_priority != 15 || s.threads[worker].weight != priority::weight(15) {
		return Err("granted lease not applied");
	}

	// The proc-like weighted load query reports every band.
	let mut s = Sched::new();
	s.init_main(priority::PRIO_HOUSE);
	let _ = s.spawn_simulated(sim_entry, priority::PRIO_TOUCH, 1).ok_or("sim spawn load touch")?;
	let _ = s.spawn_simulated(sim_entry, priority::PRIO_AGENT, 2).ok_or("sim spawn load agent")?;
	let mut buf = [0u8; 512];
	let mut out = priority::Buf::new(&mut buf);
	if s.query_load(&mut out).is_err() {
		return Err("load query write");
	}
	let text = core::str::from_utf8(out.as_bytes()).map_err(|_| "load query utf8")?;
	if !text.contains("J: load total=5376 load_milli=5250 cpus=1 interactive=5120 background=256") {
		return Err("load query summary");
	}
	if !text.contains("J: load band=10 name=touch weight=4096 share_milli=4000") {
		return Err("load query touch band");
	}
	if !text.contains("J: load band=40 name=agents weight=256 share_milli=250") {
		return Err("load query agents band");
	}
	Ok(())
}

/// Mark the current thread Done.
pub fn finish_current() {
	sched().finish_current();
}
