//! Slice 1 in-kernel self-tests, run at boot under QEMU before the kernel idles.
//!
//! Each check prints `J: selftest <name> ok` or `J: selftest <name> FAIL ...`,
//! and the run ends with `J: selftest done passed=N failed=M`, which
//! `scripts/j_kernel.pl --selftest` and `t/2345-j-kernel-slice1.t` wait for.
//!
//! The policy, frame, paging, IPC and ELF checks are synchronous and
//! deterministic; `preempt` enables the PIT timer and real kernel threads to
//! prove RT preemption, weighted share, touch-lease decay and bottom-up
//! shedding on the real scheduler.
use core::ptr;
use core::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use crate::arch;
use crate::elf::{load_elf, ElfError};
use crate::frame::{FrameAllocator, FRAME_SIZE};
use crate::ipc::{Ipc, IpcError, RIGHT_RECV, RIGHT_SEND};
use crate::paging::{AddressSpace, PTE_NX, PTE_USER, PTE_WRITE};
use crate::priority;
use crate::sched::{self, ThreadState};
use crate::storage;

static mut SMALL_FRAMES: FrameAllocator = FrameAllocator::new();

struct Report {
	passed: u32,
	failed: u32,
}

impl Report {
	fn new() -> Report {
		Report { passed: 0, failed: 0 }
	}

	fn record(&mut self, name: &str, result: Result<(), &'static str>) {
		use core::fmt::Write;
		match result {
			Ok(()) => {
				self.passed += 1;
				let _ = writeln!(crate::serial::Console, "J: selftest {} ok", name);
			}
			Err(why) => {
				self.failed += 1;
				let _ = writeln!(crate::serial::Console, "J: selftest {} FAIL {}", name, why);
			}
		}
	}

	fn finish(self) {
		use core::fmt::Write;
		let _ = writeln!(
			crate::serial::Console,
			"J: selftest done passed={} failed={}",
			self.passed, self.failed
		);
	}
}

/// Run every slice-1 self-test in order and print the summary.
pub fn run_all() {
	let mut report = Report::new();
	report.record("frame", test_frame());
	report.record("paging", test_paging());
	report.record("priority", priority::selftest_policy());
	report.record("sched_policy", sched::selftest_policy());
	report.record("ipc", test_ipc());
	report.record("elf", test_elf());
	report.record("preempt", test_preempt());
	report.record("ring3", test_ring3());
	report.record("ring3_elf", test_ring3_elf());
	report.record("handoff", crate::handoff_boot::selftest());
	report.record("services", crate::services::selftest());
	report.record("smp", test_smp());
	report.record("storage", storage::selftest());
	report.record("vpn_l3", test_vpn_l3());
	report.record("hw_bringup", test_hw_bringup());
	report.record("nvme_driver", test_nvme_driver());
	report.record("ahci_driver", test_ahci_driver());
	report.record("nic_dhcp", test_nic_dhcp());
	report.finish();
}

// --- frames -----------------------------------------------------------------

fn test_frame() -> Result<(), &'static str> {
	let frames = crate::frame::global();
	let before = frames.free_count();
	if before < 8 {
		return Err("too few free frames");
	}
	let a = frames.alloc().ok_or("alloc a")?;
	let b = frames.alloc().ok_or("alloc b")?;
	let c = frames.alloc().ok_or("alloc c")?;
	if a & (FRAME_SIZE - 1) != 0 || b & (FRAME_SIZE - 1) != 0 || c & (FRAME_SIZE - 1) != 0 {
		return Err("unaligned frame");
	}
	if a == b || b == c || a == c {
		return Err("duplicate frame");
	}
	if !frames.contains(a) {
		return Err("outside region");
	}
	if frames.is_allocated(a) != Some(true) {
		return Err("bitmap not set");
	}
	unsafe {
		ptr::write_volatile(a as *mut u64, 0x1234_5678_9ABC_DEF0);
		if ptr::read_volatile(a as *const u64) != 0x1234_5678_9ABC_DEF0 {
			return Err("frame not readable");
		}
	}
	if frames.free(b).is_err() {
		return Err("free b");
	}
	if frames.free(b).is_ok() {
		return Err("double free accepted");
	}
	let d = frames.alloc().ok_or("realloc")?;
	if d != b {
		return Err("freed frame not reused");
	}
	if frames.free(a).is_err() || frames.free(c).is_err() || frames.free(d).is_err() {
		return Err("free a/c/d");
	}
	if frames.free_count() != before {
		return Err("frame leak");
	}

	// A small isolated allocator pins capacity, contiguous runs and OOB checks.
	let small = unsafe { &mut *ptr::addr_of_mut!(SMALL_FRAMES) };
	small.init(0x10_0000, FRAME_SIZE * 4);
	let mut addrs = [0u64; 4];
	for slot in addrs.iter_mut() {
		*slot = small.alloc().ok_or("small alloc")?;
	}
	if small.alloc().is_some() {
		return Err("over-allocated capacity");
	}
	if small.free(addrs[1]).is_err() {
		return Err("small free");
	}
	if small.alloc() != Some(addrs[1]) {
		return Err("small reuse");
	}
	if small.free(0x10_0000 + FRAME_SIZE * 9).is_ok() {
		return Err("out-of-range free accepted");
	}
	if small.alloc_contiguous(5).is_some() {
		return Err("contiguous over-alloc accepted");
	}
	Ok(())
}

// --- paging -----------------------------------------------------------------

fn test_paging() -> Result<(), &'static str> {
	let frames = crate::frame::global();
	let mut a = AddressSpace::new(frames).map_err(|_| "space a")?;
	let mut b = AddressSpace::new(frames).map_err(|_| "space b")?;
	let fa = frames.alloc_zeroed().ok_or("frame a")?;
	let fb = frames.alloc_zeroed().ok_or("frame b")?;
	let va = 0x0000_0080_0000_4000u64; // PML4 slot 1, away from the identity map
	if a.map_page(frames, va, fa, PTE_WRITE | PTE_USER).is_err() {
		return Err("map a");
	}
	if b.map_page(frames, va, fb, PTE_WRITE).is_err() {
		return Err("map b");
	}
	if a.translate(va) != Some(fa) || b.translate(va) != Some(fb) {
		return Err("translate");
	}
	if a.translate(va + FRAME_SIZE).is_some() {
		return Err("unmapped page translates");
	}
	let (_, flags_a) = a.translate_flags(va).ok_or("flags a")?;
	let (_, flags_b) = b.translate_flags(va).ok_or("flags b")?;
	if flags_a & PTE_USER == 0 || flags_b & PTE_USER != 0 {
		return Err("permission flags");
	}
	unsafe {
		ptr::write_volatile(fa as *mut u64, 0xAAAA_0000);
		ptr::write_volatile(fb as *mut u64, 0xBBBB_0000);
		if ptr::read_volatile(fa as *const u64) != 0xAAAA_0000
			|| ptr::read_volatile(fb as *const u64) != 0xBBBB_0000
		{
			return Err("address-space isolation");
		}
	}
	if a.map_page(frames, va, fa, PTE_WRITE).is_ok() {
		return Err("duplicate map accepted");
	}
	if a.map_page(frames, va + 1, fa, PTE_WRITE).is_ok() {
		return Err("unaligned map accepted");
	}
	if a.unmap_page(va) != Ok(fa) {
		return Err("unmap");
	}
	if a.translate(va).is_some() || b.translate(va) != Some(fb) {
		return Err("unmap isolation");
	}
	if a.unmap_page(va).is_ok() {
		return Err("double unmap accepted");
	}

	// Kernel identity map: 2 MiB pages, low 4 GiB, and shareable into a space.
	let kroot = unsafe { j_hal::x86::read_cr3() };
	let kernel = AddressSpace::from_root(kroot);
	if kernel.translate(0x10_0000) != Some(0x10_0000) {
		return Err("kernel identity low");
	}
	if kernel.translate(0x8000_0000) != Some(0x8000_0000) {
		return Err("kernel identity high");
	}
	let mut shared = AddressSpace::new(frames).map_err(|_| "space shared")?;
	shared.share_kernel_half(kroot);
	if shared.translate(0x20_0000) != Some(0x20_0000) {
		return Err("shared kernel half");
	}
	if shared.translate(va).is_some() {
		return Err("shared space leaked user mapping");
	}
	Ok(())
}

// --- capability IPC ---------------------------------------------------------

fn test_ipc() -> Result<(), &'static str> {
	let mut ipc = Ipc::new();
	// A (process 0) owns the bootstrap endpoint ep1 and the reply endpoint ep3.
	let (ep1, a_ep1) = ipc.create_endpoint(0).map_err(|_| "create ep1")?;
	let (ep3, a_ep3) = ipc.create_endpoint(0).map_err(|_| "create ep3")?;
	let b_recv = ipc.grant(0, a_ep1, 1, RIGHT_RECV).map_err(|_| "grant b recv")?;
	if ipc.capability_count(1) != 1 {
		return Err("unexpected B capability count");
	}
	// A sends a capability to ep3 (SEND only) with a message on ep1.
	if ipc
		.send_cap(0, a_ep1, [0x1111, 0x2222, 0x3333], a_ep3, RIGHT_SEND)
		.is_err()
	{
		return Err("send_cap");
	}
	let got = ipc.recv(1, b_recv).map_err(|_| "b recv")?;
	if got.words != [0x1111, 0x2222, 0x3333] {
		return Err("payload mismatch");
	}
	let b_send = got.cap_handle.ok_or("no delegated capability")?;
	if ipc.rights_of(1, b_send) != Some(RIGHT_SEND) {
		return Err("delegated rights not clipped");
	}
	// B cannot receive on the send-only handle, nor grant it onward.
	if ipc.recv(1, b_send) != Err(IpcError::RightsDenied) {
		return Err("recv on send-only handle");
	}
	if ipc.grant(1, b_send, 2, RIGHT_SEND) != Err(IpcError::RightsDenied) {
		return Err("grant without RIGHT_GRANT");
	}
	// B sends "pong" on the delegated capability; A receives on its own handle.
	if ipc.send(1, b_send, [0xAAAA, 0xBBBB, 0xCCCC]).is_err() {
		return Err("b send on delegated cap");
	}
	let pong = ipc.recv(0, a_ep3).map_err(|_| "a recv pong")?;
	if pong.words != [0xAAAA, 0xBBBB, 0xCCCC] {
		return Err("pong payload mismatch");
	}
	// No ambient authority: process 2 holds no handles.
	if ipc.send(2, 0, [0; 3]) != Err(IpcError::InvalidCapability) {
		return Err("ambient send accepted");
	}
	if ipc.recv(2, 0) != Err(IpcError::InvalidCapability) {
		return Err("ambient recv accepted");
	}
	// Rights: B cannot send on a receive-only handle.
	if ipc.send(1, b_recv, [0; 3]) != Err(IpcError::RightsDenied) {
		return Err("send on recv-only handle");
	}
	// Bounded queue.
	for i in 0..4u64 {
		if ipc.send(0, a_ep1, [i, 0, 0]).is_err() {
			return Err("queue fill");
		}
	}
	if ipc.send(0, a_ep1, [9, 0, 0]) != Err(IpcError::QueueFull) {
		return Err("queue overflow accepted");
	}
	// Destroying ep3 revokes every handle to it.
	if ipc.destroy_endpoint(ep3).is_err() {
		return Err("destroy ep3");
	}
	if ipc.send(1, b_send, [0; 3]) != Err(IpcError::InvalidCapability) {
		return Err("revoked capability still usable");
	}
	// A closed handle is invalid too.
	if ipc.close(0, a_ep1).is_err() {
		return Err("close");
	}
	if ipc.recv(0, a_ep1) != Err(IpcError::InvalidCapability) {
		return Err("closed capability usable");
	}
	let _ = ep1;
	Ok(())
}

// --- ELF64 loader -----------------------------------------------------------

fn put_u16(buf: &mut [u8], at: usize, value: u16) {
	buf[at] = value as u8;
	buf[at + 1] = (value >> 8) as u8;
}

fn put_u32(buf: &mut [u8], at: usize, value: u32) {
	for i in 0..4 {
		buf[at + i] = (value >> (8 * i)) as u8;
	}
}

fn put_u64(buf: &mut [u8], at: usize, value: u64) {
	for i in 0..8 {
		buf[at + i] = (value >> (8 * i)) as u8;
	}
}

fn build_test_elf() -> [u8; 0x100] {
	let mut buf = [0u8; 0x100];
	buf[0] = 0x7F;
	buf[1] = b'E';
	buf[2] = b'L';
	buf[3] = b'F';
	buf[4] = 2; // ELFCLASS64
	buf[5] = 1; // little endian
	buf[6] = 1; // version
	put_u16(&mut buf, 16, 2); // ET_EXEC
	put_u16(&mut buf, 18, 62); // EM_X86_64
	put_u64(&mut buf, 24, 0x40_0000); // entry
	put_u64(&mut buf, 32, 64); // e_phoff
	put_u16(&mut buf, 52, 64); // e_ehsize
	put_u16(&mut buf, 54, 56); // e_phentsize
	put_u16(&mut buf, 56, 2); // e_phnum
	// PT_LOAD 1: RX code at 0x400000, file offset 0xC0, 4 bytes, 1 page.
	put_u32(&mut buf, 64, 1);
	put_u32(&mut buf, 68, 1 | 4); // PF_X | PF_R
	put_u64(&mut buf, 72, 0xC0);
	put_u64(&mut buf, 80, 0x40_0000);
	put_u64(&mut buf, 96, 4);
	put_u64(&mut buf, 104, 4096);
	put_u64(&mut buf, 112, 0x1000);
	// PT_LOAD 2: RW data at 0x401000, file offset 0xD0, 8 bytes, 2 pages.
	put_u32(&mut buf, 120, 1);
	put_u32(&mut buf, 124, 2 | 4); // PF_W | PF_R
	put_u64(&mut buf, 128, 0xD0);
	put_u64(&mut buf, 136, 0x401000);
	put_u64(&mut buf, 152, 8);
	put_u64(&mut buf, 160, 8192);
	put_u64(&mut buf, 168, 0x1000);
	buf[0xC0] = 0x90;
	buf[0xC1] = 0x90;
	buf[0xC2] = 0xC3;
	buf[0xC3] = 0xCC;
	put_u64(&mut buf, 0xD0, 0x1122_3344_5566_7788);
	buf
}

fn test_elf() -> Result<(), &'static str> {
	let buf = build_test_elf();
	let image = &buf[..0xD8];
	let frames = crate::frame::global();
	let mut space = AddressSpace::new(frames).map_err(|_| "elf space")?;
	let loaded = load_elf(frames, &mut space, image, true).map_err(|e| match e {
		ElfError::TooSmall => "elf too small",
		ElfError::BadFormat => "elf bad format",
		ElfError::BadHeader => "elf bad header",
		ElfError::BadSegment => "elf bad segment",
		ElfError::MapFailed => "elf map failed",
	})?;
	if loaded.entry != 0x40_0000 || loaded.pages != 3 {
		return Err("elf entry/pages");
	}
	if loaded.start != 0x40_0000 || loaded.end != 0x40_3000 {
		return Err("elf range");
	}
	let code_phys = space.translate(0x40_0000).ok_or("code unmapped")?;
	let (_, code_flags) = space.translate_flags(0x40_0000).ok_or("code flags")?;
	if code_flags & PTE_USER == 0 || code_flags & PTE_WRITE != 0 || code_flags & PTE_NX != 0 {
		return Err("code permissions");
	}
	unsafe {
		if ptr::read_volatile(code_phys as *const u8) != 0x90 {
			return Err("code bytes");
		}
	}
	let data_phys = space.translate(0x40_1000).ok_or("data unmapped")?;
	let (_, data_flags) = space.translate_flags(0x40_1000).ok_or("data flags")?;
	if data_flags & PTE_WRITE == 0 || data_flags & PTE_NX == 0 || data_flags & PTE_USER == 0 {
		return Err("data permissions");
	}
	unsafe {
		if ptr::read_volatile(data_phys as *const u64) != 0x1122_3344_5566_7788 {
			return Err("data bytes");
		}
	}
	let tail_phys = space.translate(0x40_2000).ok_or("bss page unmapped")?;
	unsafe {
		if ptr::read_volatile(tail_phys as *const u8) != 0 {
			return Err("bss page not zeroed");
		}
	}
	// Bad magic, truncated image and out-of-bounds segment are refused.
	let mut bad = build_test_elf();
	bad[0] = 0;
	let mut other = AddressSpace::new(frames).map_err(|_| "elf bad space")?;
	if load_elf(frames, &mut other, &bad[..0xD8], true) != Err(ElfError::BadFormat) {
		return Err("bad magic accepted");
	}
	if load_elf(frames, &mut other, &buf[..10], true) != Err(ElfError::TooSmall) {
		return Err("truncated image accepted");
	}
	let mut oob = build_test_elf();
	put_u64(&mut oob, 96, 0x1000); // seg1 filesz runs past the image
	if load_elf(frames, &mut other, &oob[..0xD8], true) != Err(ElfError::BadSegment) {
		return Err("out-of-bounds segment accepted");
	}
	if other.translate(0x40_0000).is_some() {
		return Err("failed load left mappings");
	}
	Ok(())
}

// --- real preemption --------------------------------------------------------

static STOP_HOUSE: AtomicBool = AtomicBool::new(false);
static HOUSE_CNT: AtomicU64 = AtomicU64::new(0);
static STOP_HOUSE2: AtomicBool = AtomicBool::new(false);
static HOUSE2_CNT: AtomicU64 = AtomicU64::new(0);
static STOP_TOUCH: AtomicBool = AtomicBool::new(false);
static TOUCH_CNT: AtomicU64 = AtomicU64::new(0);
static STOP_TOUCH2: AtomicBool = AtomicBool::new(false);
static TOUCH2_CNT: AtomicU64 = AtomicU64::new(0);
static STOP_AGENT: AtomicBool = AtomicBool::new(false);
static AGENT_CNT: AtomicU64 = AtomicU64::new(0);
static STOP_BATCH: AtomicBool = AtomicBool::new(false);
static BATCH_CNT: AtomicU64 = AtomicU64::new(0);
static RT_HOUSE_ID: AtomicU64 = AtomicU64::new(0);
static RT_END: AtomicU64 = AtomicU64::new(0);
static RT_HOUSE_DELTA: AtomicU64 = AtomicU64::new(u64::MAX);

macro_rules! spinner {
	($name:ident, $stop:ident, $cnt:ident) => {
		fn $name() {
			while !$stop.load(Ordering::Relaxed) {
				$cnt.fetch_add(1, Ordering::Relaxed);
				core::hint::spin_loop();
			}
		}
	};
}
spinner!(house_thread, STOP_HOUSE, HOUSE_CNT);
spinner!(house2_thread, STOP_HOUSE2, HOUSE2_CNT);
spinner!(touch_thread, STOP_TOUCH, TOUCH_CNT);
spinner!(touch2_thread, STOP_TOUCH2, TOUCH2_CNT);
spinner!(agent_thread, STOP_AGENT, AGENT_CNT);
spinner!(batch_thread, STOP_BATCH, BATCH_CNT);

fn rt_thread() {
	let house_id = RT_HOUSE_ID.load(Ordering::Relaxed) as usize;
	let before = {
		let s = sched::sched();
		s.threads[house_id].cpu_ticks
	};
	let end = RT_END.load(Ordering::Relaxed);
	while sched::now_tick() < end {
		core::hint::spin_loop();
	}
	let after = {
		let s = sched::sched();
		s.threads[house_id].cpu_ticks
	};
	RT_HOUSE_DELTA.store(after.wrapping_sub(before), Ordering::Relaxed);
}

fn wait_done(id: usize, limit_ticks: u64) -> bool {
	let start = sched::now_tick();
	loop {
		let state = {
			let s = sched::sched();
			unsafe { core::ptr::read_volatile(core::ptr::addr_of!(s.threads[id].state)) }
		};
		if state == ThreadState::Done {
			return true;
		}
		if sched::now_tick() >= start + limit_ticks {
			return false;
		}
		let next = (sched::now_tick() + 3).min(start + limit_ticks);
		sched::sleep_until(next);
	}
}

fn test_preempt() -> Result<(), &'static str> {
	sched::sched().init_main(priority::PRIO_HOUSE);
	arch::init_interrupts();
	let spin_start = sched::now_tick();
	let mut guard = 0u64;
	while sched::now_tick() == spin_start && guard < 50_000_000 {
		guard += 1;
		core::hint::spin_loop();
	}
	if sched::now_tick() == spin_start {
		return Err("timer interrupt never fired");
	}

	// Phase A: RT preempts a running House thread for its whole window.
	STOP_HOUSE.store(false, Ordering::Relaxed);
	HOUSE_CNT.store(0, Ordering::Relaxed);
	let house = sched::sched()
		.spawn(house_thread, priority::PRIO_HOUSE, 1)
		.ok_or("spawn house")?;
	sched::sleep_until(sched::now_tick() + 5);
	if sched::sched().threads[house].cpu_ticks == 0 {
		return Err("house never ran");
	}
	RT_HOUSE_ID.store(house as u64, Ordering::Relaxed);
	let rt_end = sched::now_tick() + 15;
	RT_END.store(rt_end, Ordering::Relaxed);
	RT_HOUSE_DELTA.store(u64::MAX, Ordering::Relaxed);
	let rt = sched::sched()
		.spawn(rt_thread, priority::PRIO_MEDIA_RT, 1)
		.ok_or("spawn rt")?;
	sched::sleep_until(rt_end + 2);
	if !wait_done(rt, 30) {
		return Err("rt thread stuck");
	}
	let rt_ticks = sched::sched().threads[rt].cpu_ticks;
	if rt_ticks < 10 {
		return Err("rt did not run continuously");
	}
	let delta = RT_HOUSE_DELTA.load(Ordering::Relaxed);
	if delta != u64::MAX && delta > 1 {
		return Err("house ran during rt");
	}
	STOP_HOUSE.store(true, Ordering::Relaxed);
	if !wait_done(house, 30) {
		return Err("house thread stuck");
	}
	if HOUSE_CNT.load(Ordering::Relaxed) == 0 {
		return Err("house counter zero");
	}

	// Phase B: Touch (4096) vs House (1024) weighted fair share ≈ 4:1.
	STOP_TOUCH.store(false, Ordering::Relaxed);
	STOP_HOUSE2.store(false, Ordering::Relaxed);
	TOUCH_CNT.store(0, Ordering::Relaxed);
	HOUSE2_CNT.store(0, Ordering::Relaxed);
	let touch = sched::sched()
		.spawn(touch_thread, priority::PRIO_TOUCH, 2)
		.ok_or("spawn touch")?;
	let house2 = sched::sched()
		.spawn(house2_thread, priority::PRIO_HOUSE, 2)
		.ok_or("spawn house2")?;
	sched::sleep_until(sched::now_tick() + 80);
	STOP_TOUCH.store(true, Ordering::Relaxed);
	STOP_HOUSE2.store(true, Ordering::Relaxed);
	if !wait_done(touch, 40) || !wait_done(house2, 40) {
		return Err("weighted threads stuck");
	}
	let touch_ticks = sched::sched().threads[touch].cpu_ticks;
	let house2_ticks = sched::sched().threads[house2].cpu_ticks;
	if touch_ticks == 0 || house2_ticks == 0 || touch_ticks <= house2_ticks * 2 {
		return Err("touch/house weighted share");
	}
	if TOUCH_CNT.load(Ordering::Relaxed) == 0 || HOUSE2_CNT.load(Ordering::Relaxed) == 0 {
		return Err("spinner counters zero");
	}

	// Phase C: Touch demand sheds Agent/Batch; quiet box lets them run 4:1.
	STOP_TOUCH2.store(false, Ordering::Relaxed);
	STOP_AGENT.store(false, Ordering::Relaxed);
	STOP_BATCH.store(false, Ordering::Relaxed);
	TOUCH2_CNT.store(0, Ordering::Relaxed);
	AGENT_CNT.store(0, Ordering::Relaxed);
	BATCH_CNT.store(0, Ordering::Relaxed);
	let touch2 = sched::sched()
		.spawn(touch2_thread, priority::PRIO_TOUCH, 3)
		.ok_or("spawn touch2")?;
	let agent = sched::sched()
		.spawn(agent_thread, priority::PRIO_AGENT, 4)
		.ok_or("spawn agent")?;
	let batch = sched::sched()
		.spawn(batch_thread, priority::PRIO_BATCH, 5)
		.ok_or("spawn batch")?;
	sched::sleep_until(sched::now_tick() + 60);
	if sched::sched().threads[agent].cpu_ticks != 0
		|| sched::sched().threads[batch].cpu_ticks != 0
	{
		return Err("agent/batch ran under touch load");
	}
	STOP_TOUCH2.store(true, Ordering::Relaxed);
	if !wait_done(touch2, 40) {
		return Err("touch2 stuck");
	}
	let before_agent = sched::sched().threads[agent].cpu_ticks;
	let before_batch = sched::sched().threads[batch].cpu_ticks;
	sched::sleep_until(sched::now_tick() + 60);
	let agent_delta = sched::sched().threads[agent].cpu_ticks.saturating_sub(before_agent);
	let batch_delta = sched::sched().threads[batch].cpu_ticks.saturating_sub(before_batch);
	if agent_delta == 0 || batch_delta == 0 || agent_delta <= batch_delta {
		return Err("background weighted share");
	}
	STOP_AGENT.store(true, Ordering::Relaxed);
	STOP_BATCH.store(true, Ordering::Relaxed);
	if !wait_done(agent, 40) || !wait_done(batch, 40) {
		return Err("background threads stuck");
	}
	if sched::sched().switches == 0 {
		return Err("no context switches observed");
	}
	Ok(())
}

// --- ring-3 user programs, syscalls and timer preemption --------------------

fn read_phys_u64(phys: u64, off: u64) -> u64 {
	unsafe { ptr::read_volatile((phys + off) as *const u64) }
}

fn test_ring3() -> Result<(), &'static str> {
	crate::ring3::init();
	if !j_hal::x86::interrupts_enabled() {
		return Err("interrupts are not running");
	}
	sched::sched().init_main(priority::PRIO_HOUSE);
	crate::ring3::reset_processes();
	*crate::ring3::ipc() = Ipc::new();

	// Process 1 owns the bootstrap endpoint ep1 and the reply endpoint ep3;
	// process 2 is granted only RIGHT_RECV on ep1 (no ambient authority).
	let (ep1, a_ep1) = crate::ring3::ipc()
		.create_endpoint(1)
		.map_err(|_| "create ep1")?;
	let _ = ep1;
	let (_ep3, a_ep3) = crate::ring3::ipc()
		.create_endpoint(1)
		.map_err(|_| "create ep3")?;
	let b_recv = crate::ring3::ipc()
		.grant(1, a_ep1, 2, RIGHT_RECV)
		.map_err(|_| "grant b recv")?;
	let code_a = crate::ring3::user_program_a();
	let code_b = crate::ring3::user_program_b();
	let thread_a = crate::ring3::spawn_user(
		1,
		priority::PRIO_HOUSE,
		code_a,
		&[],
		a_ep1 as u64,
		a_ep3 as u64,
		crate::ring3::DATA_VA,
	)?;
	let thread_b = crate::ring3::spawn_user(
		2,
		priority::PRIO_HOUSE,
		code_b,
		&[],
		b_recv as u64,
		crate::ring3::DATA_VA,
		0,
	)?;

	// Both programs spin in ring 3 after the exchange; only the timer can
	// preempt one so the other makes progress.
	sched::sleep_until(sched::now_tick() + 120);
	unsafe {
		j_hal::x86::cli();
	}
	let outcome = check_ring3(thread_a, thread_b);
	{
		let s = sched::sched();
		s.threads[thread_a].state = ThreadState::Done;
		s.threads[thread_b].state = ThreadState::Done;
	}
	unsafe {
		j_hal::x86::sti();
	}
	outcome
}

fn check_ring3(thread_a: usize, thread_b: usize) -> Result<(), &'static str> {
	let a_phys = crate::ring3::data_frame(1).ok_or("A data frame")?;
	let b_phys = crate::ring3::data_frame(2).ok_or("B data frame")?;
	if a_phys == b_phys {
		return Err("user address spaces share a data frame");
	}
	if crate::ring3::proc_translate(1, crate::ring3::DATA_VA) != Some(a_phys)
		|| crate::ring3::proc_translate(2, crate::ring3::DATA_VA) != Some(b_phys)
	{
		return Err("DATA_VA does not resolve per process");
	}
	// The shared kernel identity map stays supervisor-only in a user space.
	match crate::ring3::proc_flags(1, 0x20_0000) {
		Some((_, flags)) if flags & PTE_USER == 0 => {}
		_ => return Err("kernel mapping is user accessible"),
	}
	// Program A: delegated cap sent, pong received, cap handle absent, spun.
	if read_phys_u64(a_phys, 0) != 0 {
		return Err("A send_cap failed");
	}
	if read_phys_u64(a_phys, 8) != 0 {
		return Err("A recv failed");
	}
	if read_phys_u64(a_phys, 16) != 0xAAAA
		|| read_phys_u64(a_phys, 24) != 0xBBBB
		|| read_phys_u64(a_phys, 32) != 0xCCCC
	{
		return Err("A pong payload");
	}
	if read_phys_u64(a_phys, 40) != u64::MAX {
		return Err("A pong carried unexpected cap");
	}
	if read_phys_u64(a_phys, 48) == 0 {
		return Err("A never spun in ring 3");
	}
	// Program B: received the payload and a send-only reply cap, was denied
	// receive on it, was refused an unheld handle, replied, yielded, spun.
	if read_phys_u64(b_phys, 0) != 0x1111
		|| read_phys_u64(b_phys, 8) != 0
		|| read_phys_u64(b_phys, 16) != 0
	{
		return Err("B payload");
	}
	if read_phys_u64(b_phys, 24) >= (crate::ipc::MAX_CAPS as u64) {
		return Err("B delegated handle");
	}
	if read_phys_u64(b_phys, 32) != 0 {
		return Err("B recv failed");
	}
	if read_phys_u64(b_phys, 40) != crate::ring3::E_RIGHTS_DENIED as u64 {
		return Err("B recv on send-only cap not denied");
	}
	if read_phys_u64(b_phys, 48) != crate::ring3::E_INVALID_CAPABILITY as u64 {
		return Err("B ambient send not refused");
	}
	if read_phys_u64(b_phys, 56) != 0 {
		return Err("B reply send failed");
	}
	if read_phys_u64(b_phys, 64) != 0 {
		return Err("B yield failed");
	}
	if read_phys_u64(b_phys, 80) != crate::ring3::E_NO_CAPABILITY as u64 {
		return Err("B priority raise without PRIORITY_GRANT not refused");
	}
	if read_phys_u64(b_phys, 88) != 30 {
		return Err("B priority set did not accept the JPN");
	}
	if read_phys_u64(b_phys, 96) != crate::ring3::E_NOT_FOUND as u64 {
		return Err("B priority set on an empty thread slot not refused");
	}
	if read_phys_u64(b_phys, 72) == 0 {
		return Err("B never spun in ring 3");
	}
	let s = sched::sched();
	if s.threads[thread_a].cpu_ticks == 0 || s.threads[thread_b].cpu_ticks == 0 {
		return Err("a user thread never ran");
	}
	if s.switches == 0 {
		return Err("no timer context switch in ring 3");
	}
	Ok(())
}

// --- ring-3 user programs loaded from ELF64 images --------------------------

/// Wrap `code` in an ELF64 ET_EXEC image with one RX PT_LOAD at `vaddr`
/// (entry = `vaddr`) using the laid-out `build_test_elf` header shape.
fn build_user_elf(buf: &mut [u8], code: &[u8], vaddr: u64) -> Option<usize> {
	let code_off = 0xC0usize;
	let len = code_off + code.len();
	if code.is_empty() || len > buf.len() {
		return None;
	}
	for b in buf[..len].iter_mut() {
		*b = 0;
	}
	buf[0] = 0x7F;
	buf[1] = b'E';
	buf[2] = b'L';
	buf[3] = b'F';
	buf[4] = 2; // ELFCLASS64
	buf[5] = 1; // little endian
	buf[6] = 1; // version
	put_u16(buf, 16, 2); // ET_EXEC
	put_u16(buf, 18, 62); // EM_X86_64
	put_u64(buf, 24, vaddr); // entry
	put_u64(buf, 32, 64); // e_phoff
	put_u16(buf, 52, 64); // e_ehsize
	put_u16(buf, 54, 56); // e_phentsize
	put_u16(buf, 56, 1); // e_phnum
	// One RX PT_LOAD: the program code at vaddr, one page in memory.
	put_u32(buf, 64, 1);
	put_u32(buf, 68, 1 | 4); // PF_X | PF_R
	put_u64(buf, 72, code_off as u64);
	put_u64(buf, 80, vaddr);
	put_u64(buf, 96, code.len() as u64);
	put_u64(buf, 104, 4096);
	put_u64(buf, 112, 0x1000);
	buf[code_off..code_off + code.len()].copy_from_slice(code);
	Some(len)
}

/// Two ELF64 user program images are loaded through the ELF loader into
/// isolated address spaces, started in ring 3 and exchange a capability-hosted
/// message and reply under timer preemption (the same contract as `ring3`).
fn test_ring3_elf() -> Result<(), &'static str> {
	crate::ring3::init();
	if !j_hal::x86::interrupts_enabled() {
		return Err("interrupts are not running");
	}
	sched::sched().init_main(priority::PRIO_HOUSE);
	crate::ring3::reset_processes();
	*crate::ring3::ipc() = Ipc::new();
	let (ep1, a_ep1) = crate::ring3::ipc()
		.create_endpoint(1)
		.map_err(|_| "create ep1")?;
	let _ = ep1;
	let (_ep3, a_ep3) = crate::ring3::ipc()
		.create_endpoint(1)
		.map_err(|_| "create ep3")?;
	let b_recv = crate::ring3::ipc()
		.grant(1, a_ep1, 2, RIGHT_RECV)
		.map_err(|_| "grant b recv")?;
	let vaddr = crate::ring3::CODE_VA;
	let mut image_a = [0u8; 0x200];
	let mut image_b = [0u8; 0x200];
	let len_a = build_user_elf(&mut image_a, crate::ring3::user_program_a(), vaddr)
		.ok_or("build elf A")?;
	let len_b = build_user_elf(&mut image_b, crate::ring3::user_program_b(), vaddr)
		.ok_or("build elf B")?;
	let thread_a = crate::ring3::spawn_elf(
		1,
		priority::PRIO_HOUSE,
		&image_a[..len_a],
		a_ep1 as u64,
		a_ep3 as u64,
		crate::ring3::DATA_VA,
	)?;
	let thread_b = crate::ring3::spawn_elf(
		2,
		priority::PRIO_HOUSE,
		&image_b[..len_b],
		b_recv as u64,
		crate::ring3::DATA_VA,
		0,
	)?;
	// An image linked in the kernel half is refused before anything is mapped.
	let mut bad = [0u8; 0x200];
	let bad_len = build_user_elf(&mut bad, crate::ring3::user_program_spin(), 0x40_0000)
		.ok_or("build bad elf")?;
	if crate::ring3::spawn_elf(3, priority::PRIO_HOUSE, &bad[..bad_len], 0, 0, 0).is_ok() {
		return Err("kernel-half ELF image accepted");
	}
	// Both programs spin in ring 3 after the exchange; only the timer can
	// preempt one so the other makes progress.
	sched::sleep_until(sched::now_tick() + 120);
	unsafe {
		j_hal::x86::cli();
	}
	let outcome = check_ring3(thread_a, thread_b);
	{
		let s = sched::sched();
		s.threads[thread_a].state = ThreadState::Done;
		s.threads[thread_b].state = ThreadState::Done;
	}
	unsafe {
		j_hal::x86::sti();
	}
	outcome
}

// --- L3 VPN interface -------------------------------------------------------

/// The AEAD seam stand-in for the VPN selftest (`j-vpn` supplies the cipher).
struct VpnMockCrypto;

fn vpn_mock_tag(key: &[u8; 32], counter: u64, aad: &[u8], data: &[u8]) -> u32 {
	let mut state: u32 = 0x811c_9dc5 ^ (counter as u32);
	for byte in key.iter().chain(aad.iter()).chain(data.iter()) {
		state = (state ^ (*byte as u32)).wrapping_mul(0x0100_0193);
	}
	state
}

impl j_vpn_l3::PacketCrypto for VpnMockCrypto {
	fn seal(
		&self,
		_algorithm: u8,
		key: &[u8; 32],
		counter: u64,
		aad: &[u8],
		plaintext: &[u8],
		out: &mut [u8],
	) -> Result<usize, ()> {
		if out.len() < plaintext.len() + 4 {
			return Err(());
		}
		out[..plaintext.len()].copy_from_slice(plaintext);
		let tag = vpn_mock_tag(key, counter, aad, plaintext);
		out[plaintext.len()..plaintext.len() + 4].copy_from_slice(&tag.to_be_bytes());
		Ok(plaintext.len() + 4)
	}

	fn open(
		&self,
		_algorithm: u8,
		key: &[u8; 32],
		counter: u64,
		aad: &[u8],
		ciphertext: &[u8],
		out: &mut [u8],
	) -> Result<usize, ()> {
		if ciphertext.len() < 4 {
			return Err(());
		}
		let len = ciphertext.len() - 4;
		if out.len() < len {
			return Err(());
		}
		let tag = u32::from_be_bytes([
			ciphertext[len],
			ciphertext[len + 1],
			ciphertext[len + 2],
			ciphertext[len + 3],
		]);
		if tag != vpn_mock_tag(key, counter, aad, &ciphertext[..len]) {
			return Err(());
		}
		out[..len].copy_from_slice(&ciphertext[..len]);
		Ok(len)
	}
}

static mut VPN_INTERFACE: Option<j_vpn_l3::VpnL3> = None;

fn vpn_inner(dst: [u8; 4]) -> [u8; 28] {
	let mut p = [0u8; 28];
	p[0] = 0x45;
	p[2..4].copy_from_slice(&28u16.to_be_bytes());
	p[8] = 64;
	p[9] = 17; // UDP
	p[12..16].copy_from_slice(&[100, 64, 0, 1]);
	p[16..20].copy_from_slice(&dst);
	p[20..22].copy_from_slice(&5000u16.to_be_bytes());
	p[22..24].copy_from_slice(&53u16.to_be_bytes());
	p[24..26].copy_from_slice(&8u16.to_be_bytes());
	p[26] = b'q';
	p
}

fn test_vpn_l3() -> Result<(), &'static str> {
	use j_vpn_l3::{
		Cap, InterfaceConfig, NatRule, PacketCrypto, VpnError, VpnL3, OP_ALL, VPN_MTU, VPN_TRANSPORT_PORT,
	};
	unsafe {
		ptr::write(ptr::addr_of_mut!(VPN_INTERFACE), Some(VpnL3::new()));
	}
	let vpn = unsafe {
		match (*ptr::addr_of_mut!(VPN_INTERFACE)).as_mut() {
			Some(v) => v,
			None => return Err("vpn static"),
		}
	};
	let owner = Cap::new(0xA5A5_0001, OP_ALL);
	vpn.open(owner).map_err(|_| "vpn open")?;
	vpn.configure_interface(
		owner,
		InterfaceConfig {
			local_ip: [100, 64, 0, 1],
			prefix_len: 24,
			mtu: VPN_MTU as u16,
			outer_ip: [198, 51, 100, 10],
			outer_mac: [0x02, 0, 0, 0, 0, 0x01],
		},
	)
	.map_err(|_| "vpn interface")?;
	vpn.bind_transport(owner, VPN_TRANSPORT_PORT).map_err(|_| "vpn transport")?;
	vpn.add_peer(
		owner,
		7,
		[100, 64, 0, 0],
		24,
		[198, 51, 100, 20],
		[0x02, 0, 0, 0, 0, 0x02],
		false,
	)
	.map_err(|_| "vpn peer")?;
	vpn.add_nat_rule(owner, NatRule::LanInbound { peer: 7 }).map_err(|_| "vpn nat")?;
	vpn.install_key(owner, 7, 1, 3, [0x42; 32]).map_err(|_| "vpn key")?;
	let crypto = VpnMockCrypto;
	let inner = vpn_inner([100, 64, 0, 9]);
	vpn.tun_write(owner, &inner, &crypto).map_err(|_| "vpn tun_write")?;
	let mut frame = [0u8; j_vpn_l3::MAX_FRAME];
	let flen = vpn.transport_recv(owner, &mut frame).map_err(|_| "vpn transport_recv")?;
	// Feed the transport frame back in (j-net UDP parse, VPN header, epoch,
	// key, prefix grant, NAT boundary) and read the inner packet out of the TUN
	// queue; a replay of the same frame is refused and counted.
	vpn.tun_deliver(&frame[..flen], &crypto).map_err(|_| "vpn tun_deliver")?;
	let mut out = [0u8; VPN_MTU];
	let n = vpn.tun_read(owner, &mut out).map_err(|_| "vpn tun_read")?;
	if n != inner.len() || out[..n] != inner[..] {
		return Err("vpn inner packet changed");
	}
	if vpn.tun_deliver(&frame[..flen], &crypto) != Err(VpnError::Replay) {
		return Err("vpn replay accepted");
	}
	let counters = vpn.counters();
	if counters.out_packets != 1 || counters.in_packets != 1 || counters.dropped_replay != 1 {
		return Err("vpn counters");
	}
	// A destination outside the peer's prefix grant has no route.
	let outside = vpn_inner([100, 65, 1, 1]);
	if vpn.tun_write(owner, &outside, &crypto) != Err(VpnError::NoRoute) {
		return Err("vpn outside prefix accepted");
	}
	// Slice-4 net driver service wired to the L3 interface (job 00001351): open
	// the kernel VPN bridge, seal an inner packet out through the bridge and
	// the net service (`vpn_nic_frame`), then hand the resulting NIC frame to
	// `net_service::receive_frame_with_crypto`, which must route the VPN
	// transport port to the L3 interface (`tun_deliver`) rather than a socket;
	// the inner packet is read back out of the TUN queue unchanged.
	{
		use crate::net_service;
		use crate::vpn_bridge;
		let vowner = Cap::new(0xA5A5_0002, OP_ALL);
		let vb = vpn_bridge::open(
			vowner,
			InterfaceConfig {
				local_ip: [100, 64, 0, 2],
				prefix_len: 24,
				mtu: VPN_MTU as u16,
				outer_ip: [198, 51, 100, 11],
				outer_mac: [0x02, 0, 0, 0, 0, 0x11],
			},
			VPN_TRANSPORT_PORT,
		)
		.map_err(|_| "vpn bridge open")?;
		vb.add_peer(
			vowner,
			9,
			[100, 64, 0, 0],
			24,
			[198, 51, 100, 21],
			[0x02, 0, 0, 0, 0, 0x12],
			false,
		)
		.map_err(|_| "vpn bridge peer")?;
		vb.add_nat_rule(vowner, NatRule::LanInbound { peer: 9 }).map_err(|_| "vpn bridge nat")?;
		vb.install_key(vowner, 9, 1, 3, [0x24; 32]).map_err(|_| "vpn bridge key")?;
		let inner = vpn_inner([100, 64, 0, 9]);
		let mut nic = [0u8; 1600];
		let nic_len = net_service::vpn_nic_frame(vowner, &inner, &crypto, &mut nic)
			.map_err(|_| "vpn net frame")?;
		match net_service::receive_frame_with_crypto(&nic[..nic_len], &crypto)
			.map_err(|_| "vpn net receive")?
		{
			net_service::FrameOutcome::Vpn(_) => {}
			net_service::FrameOutcome::Datagram(_) => return Err("vpn frame reached a socket"),
		}
		let mut inner_out = [0u8; VPN_MTU];
		let n = vpn_bridge::read_inner(vowner, &mut inner_out).map_err(|_| "vpn bridge read")?;
		if n != inner.len() || inner_out[..n] != inner[..] {
			return Err("vpn net inner packet changed");
		}
		vpn_bridge::reset();
	}
	Ok(())
}

// --- real-hardware bring-up groundwork (Slice 8) ----------------------------

fn hw_fadt_table() -> [u8; 110] {
	let mut t = [0u8; 110];
	t[0..4].copy_from_slice(b"FACP");
	t[4..8].copy_from_slice(&110u32.to_le_bytes());
	t[46..48].copy_from_slice(&9u16.to_le_bytes());
	t[48..52].copy_from_slice(&0xB2u32.to_le_bytes());
	t[52] = 0xA1;
	t[53] = 0xA0;
	t[56..60].copy_from_slice(&0x400u32.to_le_bytes());
	t[64..68].copy_from_slice(&0x404u32.to_le_bytes());
	t[76..80].copy_from_slice(&0x408u32.to_le_bytes());
	t[80..84].copy_from_slice(&0x420u32.to_le_bytes());
	let sum = t.iter().fold(0u8, |a, b| a.wrapping_add(*b));
	t[109] = 0u8.wrapping_sub(sum);
	t
}

fn test_hw_bringup() -> Result<(), &'static str> {
	use j_acpi::hardware::{
		decode_pm1_status, lid_event as acpi_lid_event, parse_fadt, pm_ticks_to_ms, sleep_control,
		PmTimer, PowerEvent as AcpiPowerEvent, SleepState, SleepTypes, PM1_PWRBTN_STS, PM1_SLP_EN,
	};
	let table = hw_fadt_table();
	let fadt = parse_fadt(&table).map_err(|_| "fadt parse")?;
	if fadt.pm1a_control_block != 0x404 || fadt.pm_timer_block != 0x408 {
		return Err("fadt fields");
	}
	let mut pm = PmTimer::new();
	pm.sample(0x00FF_FFF0);
	if pm.sample(0x0000_0010) != 32 || pm_ticks_to_ms(3_579_545) != 1000 {
		return Err("pm timer");
	}
	if decode_pm1_status(PM1_PWRBTN_STS) != AcpiPowerEvent::PowerButton {
		return Err("pm1 decode");
	}
	let ctl = sleep_control(&SleepTypes::intel_s3(), SleepState::S3).map_err(|_| "sleep control")?;
	if ctl != ((1 << 10) | PM1_SLP_EN) {
		return Err("sleep control value");
	}
	if acpi_lid_event(true, false) != Some(AcpiPowerEvent::LidClose) {
		return Err("acpi lid edge");
	}
	// GPU: the box's HD 530 classifies, probes and sets its preferred mode.
	let kind = j_gpu::classify(j_gpu::INTEL_VENDOR, j_gpu::SKYLAKE_HD530, j_gpu::PCI_CLASS_DISPLAY)
		.map_err(|_| "gpu classify")?;
	let bars = j_gpu::BarModel {
		mmio_base: 0xDF00_0000,
		mmio_bytes: j_gpu::MIN_MMIO_BYTES,
		aperture_base: 0xC000_0000,
		aperture_bytes: j_gpu::MIN_APERTURE_BYTES,
	};
	let info = j_gpu::probe(kind, j_gpu::SKYLAKE_HD530, &bars).map_err(|_| "gpu probe")?;
	if info.kind != j_gpu::GpuKind::SkylakeGt2 {
		return Err("gpu kind");
	}
	let modes = [
		j_gpu::Mode { width: 800, height: 600, refresh_mhz: 60_000, preferred: false },
		j_gpu::Mode { width: 1920, height: 1080, refresh_mhz: 60_000, preferred: true },
	];
	let mode = j_gpu::pick_mode(&modes).map_err(|_| "gpu mode")?;
	let mut kms = j_gpu::Kms::new();
	kms.set_mode(mode, 0x2000_0000, 7680).map_err(|_| "kms set_mode")?;
	kms.page_flip(0x3000_0000).map_err(|_| "kms flip")?;
	kms.set_cursor(true, 100, 200).map_err(|_| "kms cursor")?;
	if kms.flips() != 1 || kms.cursor() != (true, 100, 200) {
		return Err("kms state");
	}
	// Power: lid close -> suspend -> lid open -> resume, and a failed suspend
	// rolls back to Running.
	let mut p = j_power::PowerManager::new(30);
	p.handle(j_power::PowerEvent::LidClose).map_err(|_| "lid close")?;
	if p.state() != j_power::PowerState::SuspendRequested {
		return Err("lid close state");
	}
	p.handle(j_power::PowerEvent::IdleTick { ticks: 30 }).map_err(|_| "idle tick")?;
	p.handle(j_power::PowerEvent::SuspendEntered).map_err(|_| "suspend")?;
	if p.state() != j_power::PowerState::Suspended {
		return Err("suspended state");
	}
	p.handle(j_power::PowerEvent::LidOpen).map_err(|_| "lid open")?;
	p.handle(j_power::PowerEvent::ResumeDone).map_err(|_| "resume")?;
	if p.state() != j_power::PowerState::Running || p.counters() != (1, 1, 0) {
		return Err("resume state");
	}
	let mut f = j_power::PowerManager::new(5);
	f.handle(j_power::PowerEvent::SleepButton).map_err(|_| "sleep button")?;
	f.handle(j_power::PowerEvent::IdleTick { ticks: 5 }).map_err(|_| "sleep idle")?;
	f.handle(j_power::PowerEvent::SuspendFailed).map_err(|_| "suspend failed")?;
	if f.state() != j_power::PowerState::WakeFailed || f.counters() != (0, 0, 1) {
		return Err("failed suspend rollback");
	}
	if j_power::lid_event(true, false) != Some(j_power::PowerEvent::LidClose) {
		return Err("power lid edge");
	}
	// Slice 8 on-hardware groundwork (job 00001375): the ACPI port-I/O glue over
	// a recording mock of the PM registers, the EDID parse, the mode-set
	// register plan read-back and the user-space GPU stack model.
	{
		use core::fmt::Write;
		use j_acpi::hardware::{
			acpi_enable_io, clear_pm1_status_io, enter_sleep_io, read_pm1_status_io,
			read_pm_timer_io, PmPortIo,
		};
		struct KernelMockIo {
			timer: u32,
			status: u16,
			writes: u32,
			sleep_port: u16,
			sleep_value: u16,
			smi_writes: u32,
		}
		impl PmPortIo for KernelMockIo {
			fn inw(&mut self, _port: u16) -> u16 {
				self.status
			}
			fn outw(&mut self, port: u16, value: u16) {
				self.writes += 1;
				self.sleep_port = port;
				self.sleep_value = value;
			}
			fn inl(&mut self, _port: u16) -> u32 {
				self.timer
			}
			fn outb(&mut self, _port: u16, _value: u8) {
				self.smi_writes += 1;
			}
		}
		let mut io = KernelMockIo {
			timer: 0x0012_3456,
			status: PM1_PWRBTN_STS | 0x8000,
			writes: 0,
			sleep_port: 0,
			sleep_value: 0,
			smi_writes: 0,
		};
		if read_pm_timer_io(&fadt, &mut io).map_err(|_| "port timer")? != 0x0012_3456 {
			return Err("port timer value");
		}
		if read_pm1_status_io(&fadt, &mut io).map_err(|_| "port status")? != (PM1_PWRBTN_STS | 0x8000) {
			return Err("port status value");
		}
		clear_pm1_status_io(&fadt, &mut io, PM1_PWRBTN_STS).map_err(|_| "port clear")?;
		let ctl = enter_sleep_io(&fadt, &mut io, &SleepTypes::intel_s3(), SleepState::S3).map_err(|_| "port sleep")?;
		if ctl != ((1 << 10) | PM1_SLP_EN)
			|| io.writes != 2
			|| io.sleep_port != 0x404
			|| io.sleep_value != ctl
		{
			return Err("port sleep write");
		}
		if !acpi_enable_io(&fadt, &mut io) || io.smi_writes != 1 {
			return Err("port acpi enable");
		}
		let mut stack = j_gpu::gpu_stack::GpuStack::new();
		let edid_block = j_gpu::edid::build_test_edid(1920, 1080, 60);
		let edid = j_gpu::edid::parse_edid(&edid_block).map_err(|_| "edid parse")?;
		let preferred = edid.preferred.ok_or("edid preferred")?;
		let chosen = j_gpu::pick_mode(&[preferred]).map_err(|_| "edid mode")?;
		if chosen.width != 1920 || chosen.height != 1080 {
			return Err("edid mode size");
		}
		let plan = j_gpu::modeset::plan_modeset(&chosen, 0x2000_0000, 7680).map_err(|_| "modeset plan")?;
		if j_gpu::modeset::verify_modeset(&plan).map_err(|_| "modeset verify")? != (1920, 1080, 0x2000_0000, 7680) {
			return Err("modeset round trip");
		}
		stack
			.submit(j_gpu::gpu_stack::GpuCommand::Alloc { handle: 1, size: 1920 * 1080 * 4 })
			.map_err(|_| "stack submit")?;
		stack.execute_next().map_err(|_| "stack alloc")?;
		let fb_addr = stack.buffer(1).ok_or("stack buffer")?.addr;
		stack.set_mode(chosen, fb_addr, 7680).map_err(|_| "stack mode")?;
		stack
			.submit(j_gpu::gpu_stack::GpuCommand::DrawRect {
				handle: 1,
				x: 0,
				y: 0,
				width: 64,
				height: 64,
				color: 0xffff_ffff,
			})
			.map_err(|_| "stack submit")?;
		stack.execute_next().map_err(|_| "stack draw")?;
		stack
			.submit(j_gpu::gpu_stack::GpuCommand::Flip { handle: 1 })
			.map_err(|_| "stack submit")?;
		stack.execute_next().map_err(|_| "stack flip")?;
		if stack.flips() != 1 || stack.executed() != 3 {
			return Err("stack counters");
		}
		let _ = writeln!(
			crate::serial::Console,
			"J: hw_bringup portio=ok sleep={} edid={}x{} modeset=ok stack=flips:{}",
			ctl,
			chosen.width,
			chosen.height,
			stack.flips()
		);
	}
	Ok(())
}

// --- Slice 8 host driver-model selftests (job 00001467) ----------------------

fn test_nvme_driver() -> Result<(), &'static str> {
	use j_block::BlockDevice;
	use j_nvme::{plan_prp, MockNvme, NvmeCommand, NvmeDisk, Prp2, QueueRing};
	let mut raw = [0u8; j_nvme::SUBMISSION_ENTRY_SIZE];
	let read = NvmeCommand::io_read(1, 0x42, 0x0000_0001_0000_0002, 8, 0x1000_0000, 0x1000_1000);
	read.encode(&mut raw);
	let decoded = NvmeCommand::decode(&raw);
	if decoded.opcode != j_nvme::OP_IO_READ
		|| decoded.cid != 0x42
		|| decoded.slba() != 0x0000_0001_0000_0002
		|| decoded.block_count() != 8
	{
		return Err("nvme command round trip");
	}
	let mut ring = QueueRing::new(8).map_err(|_| "nvme ring")?;
	for i in 0..7u16 {
		if ring.push_command() != Ok(i) {
			return Err("nvme ring push");
		}
	}
	if ring.push_command() != Err(j_nvme::NvmeError::QueueFull) {
		return Err("nvme ring full");
	}
	let _ = ring.post_completion().map_err(|_| "nvme complete")?;
	if ring.pop_completion(false) != Some(0) || ring.pop_completion(false).is_some() {
		return Err("nvme ring pop");
	}
	let mut list = [0u64; 8];
	let plan = plan_prp(0x1000_0000, 3 * 4096, 4096, 0x1000_9000, &mut list).map_err(|_| "nvme prp")?;
	if plan.prp2 != Prp2::List(0x1000_9000) || plan.list_len != 1 || list[0] != 0x1000_2000 {
		return Err("nvme prp plan");
	}
	let mut backing = [0u8; 512 * 4];
	let mock = MockNvme::new(&mut backing, 512).map_err(|_| "nvme mock")?;
	let mut disk = NvmeDisk::identify(mock, 1).map_err(|_| "nvme identify")?;
	if disk.block_count() != 4 || disk.block_size() != 512 {
		return Err("nvme geometry");
	}
	let mut block = [0u8; 512];
	for (i, byte) in block.iter_mut().enumerate() {
		*byte = (i % 251) as u8;
	}
	disk.write_block(3, &block).map_err(|_| "nvme write")?;
	let mut out = [0u8; 512];
	disk.read_block(3, &mut out).map_err(|_| "nvme read")?;
	if out != block {
		return Err("nvme readback");
	}
	Ok(())
}

fn test_ahci_driver() -> Result<(), &'static str> {
	use j_ahci::{
		build_prdt, AhciDisk, H2dFis, MockAhci, Prd, ATA_READ_DMA_EXT,
	};
	let identify = H2dFis::identify_device();
	let raw = identify.encode();
	if raw[0] != j_ahci::FIS_REGISTER_H2D || raw[2] != j_ahci::ATA_IDENTIFY_DEVICE {
		return Err("ahci fis encode");
	}
	if H2dFis::decode(&raw) != Ok(identify) {
		return Err("ahci fis decode");
	}
	let read = H2dFis::read_dma_ext(0x1234, 2);
	let read_raw = read.encode();
	if read_raw[2] != ATA_READ_DMA_EXT || H2dFis::decode(&read_raw).map_err(|_| "ahci read fis")?.lba != 0x1234 {
		return Err("ahci lba round trip");
	}
	let mut entries = [Prd { dba: 0, dbc: 0, interrupt: false }; j_ahci::MAX_PRDT_ENTRIES];
	let n = build_prdt(0x003F_0000, 0x20000, &mut entries).map_err(|_| "ahci prdt")?;
	if n != 2 || entries[0].interrupt || !entries[1].interrupt || entries[1].dba != j_ahci::PRD_4MIB_BOUNDARY {
		return Err("ahci prdt split");
	}
	let mut backing = [0u8; 512 * 2];
	let mock = MockAhci::new(&mut backing).map_err(|_| "ahci mock")?;
	let mut disk = AhciDisk::identify(mock).map_err(|_| "ahci identify")?;
	use j_block::BlockDevice;
	if disk.block_count() != 2 {
		return Err("ahci geometry");
	}
	let mut block = [0u8; 512];
	for (i, byte) in block.iter_mut().enumerate() {
		*byte = ((i * 7) % 251) as u8;
	}
	disk.write_block(1, &block).map_err(|_| "ahci write")?;
	let mut out = [0u8; 512];
	disk.read_block(1, &mut out).map_err(|_| "ahci read")?;
	if out != block {
		return Err("ahci readback");
	}
	let transport = disk.into_transport();
	if transport.writes() != 1 || transport.flushes() != 1 || transport.reads() != 1 || transport.identifys() != 1 {
		return Err("ahci counters");
	}
	Ok(())
}

fn test_nic_dhcp() -> Result<(), &'static str> {
	use j_nic::{
		apply_lease, mac_registers, parse_mac, DescRing, DhcpClient, DhcpState, MockNic, NicTransport,
	};
	use j_route::{Ipv4Addr, RouteTable};
	let mac = [0x52, 0x54, 0x00, 0x12, 0x34, 0x56];
	let (ral, rah) = mac_registers(mac);
	if parse_mac(ral, rah) != mac {
		return Err("nic mac registers");
	}
	if j_nic::ring_length_bytes(8) != Ok(128) {
		return Err("nic ring length");
	}
	let mut ring = DescRing::new(8).map_err(|_| "nic ring")?;
	if ring.push() != Ok(0) || ring.push() != Ok(1) || ring.complete() != Ok(0) || ring.in_flight() != 1 {
		return Err("nic ring");
	}
	let mut nic = MockNic::new(mac);
	let mut client = DhcpClient::new(mac, 0x1234_5678);
	let lease = client.acquire(&mut nic).map_err(|_| "nic dhcp acquire")?;
	if client.state() != DhcpState::Bound || nic.tx_count() != 2 || nic.rx_count() != 2 {
		return Err("nic dhcp exchange");
	}
	if lease.ip != [10, 0, 2, 15]
		|| lease.subnet_mask != [255, 255, 255, 0]
		|| lease.router != [10, 0, 2, 2]
		|| lease.lease_seconds != 86_400
	{
		return Err("nic dhcp lease");
	}
	if !nic.link_up() || nic.mac() != mac {
		return Err("nic transport");
	}
	let mut table = RouteTable::new();
	let index = apply_lease(&lease, &mut table).map_err(|_| "nic apply lease")?;
	if index != 0 || table.interface_count() != 1 || table.gateway() != Some(Ipv4Addr::new([10, 0, 2, 2])) {
		return Err("nic route apply");
	}
	let on_link = table.lookup(Ipv4Addr::new([10, 0, 2, 99])).map_err(|_| "nic lookup")?;
	if !on_link.on_link {
		return Err("nic on-link route");
	}
	let remote = table.lookup(Ipv4Addr::new([203, 0, 113, 1])).map_err(|_| "nic gateway lookup")?;
	if remote.next_hop != Ipv4Addr::new([10, 0, 2, 2]) {
		return Err("nic gateway route");
	}
	Ok(())
}

// --- SMP bring-up and per-CPU timer preemption -------------------------------

fn test_smp() -> Result<(), &'static str> {
	crate::ring3::init();
	if !j_hal::x86::interrupts_enabled() {
		return Err("interrupts are not running");
	}
	sched::lock();
	sched::sched().init_main(priority::PRIO_HOUSE);
	sched::unlock();
	crate::ring3::reset_processes();
	*crate::ring3::ipc() = Ipc::new();
	let online = crate::smp::start_aps();
	if online != 2 || crate::smp::online_count() != 2 {
		return Err("expected both CPUs online");
	}
	let base0 = crate::smp::user_ticks(0);
	let base1 = crate::smp::user_ticks(1);
	let code = crate::ring3::user_program_spin();
	sched::lock();
	let spawned = crate::ring3::spawn_user(
		1,
		priority::PRIO_HOUSE,
		code,
		&[],
		crate::ring3::DATA_VA,
		0,
		0,
	)
	.and_then(|a| {
		crate::ring3::spawn_user(
			2,
			priority::PRIO_HOUSE,
			code,
			&[],
			crate::ring3::DATA_VA,
			0,
			0,
		)
		.map(|b| (a, b))
	});
	sched::unlock();
	let (thread_a, thread_b) = spawned?;
	// Both CPUs run a user spinner in ring 3; only each CPU's timer can
	// preempt its thread so the other makes progress.
	sched::sleep_until(sched::now_tick() + 80);
	unsafe {
		j_hal::x86::cli();
	}
	let outcome = check_smp(thread_a, thread_b, base0, base1);
	{
		let s = sched::sched();
		s.threads[thread_a].state = ThreadState::Done;
		s.threads[thread_b].state = ThreadState::Done;
	}
	unsafe {
		j_hal::x86::sti();
	}
	outcome
}

fn check_smp(thread_a: usize, thread_b: usize, base0: u64, base1: u64) -> Result<(), &'static str> {
	if crate::smp::online_count() != 2 {
		return Err("CPU 1 went offline");
	}
	let a_phys = crate::ring3::data_frame(1).ok_or("A data frame")?;
	let b_phys = crate::ring3::data_frame(2).ok_or("B data frame")?;
	if a_phys == b_phys {
		return Err("user address spaces share a data frame");
	}
	if read_phys_u64(a_phys, 0) == 0 || read_phys_u64(b_phys, 0) == 0 {
		return Err("a user spinner did not run");
	}
	if crate::smp::user_ticks(0) <= base0 {
		return Err("no user-mode timer tick on CPU 0");
	}
	if crate::smp::user_ticks(1) <= base1 {
		return Err("no user-mode timer tick on CPU 1");
	}
	let s = sched::sched();
	if s.threads[thread_a].cpu_ticks == 0 || s.threads[thread_b].cpu_ticks == 0 {
		return Err("a user thread never ran");
	}
	if s.cpus != 2 {
		return Err("scheduler still UP");
	}
	if !s.cpu_online[1] {
		return Err("CPU 1 scheduler slot went offline");
	}
	Ok(())
}
