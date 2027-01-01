//! Ring-3 driver service (`docs/j-kernel.md` Slice 3).
//!
//! A driver service runs as an unprivileged user-mode process. It presents a
//! `DRIVER_GRANT` capability bit and a device index to the kernel's driver
//! syscalls; the kernel derives the service identity and token itself (no
//! ambient authority), binds the `j-drivers` manifest for that device in the
//! HAL, and answers each MMIO/DMA check from the HAL grant table:
//!
//! - syscall 7 `j_driver_bind(device_index, caps)`: bind the manifest for the
//!   caller's device (0 takes the IRQ line, 1 the second DMA window); returns
//!   0 or a negative errno;
//! - syscall 8 `j_driver_check(kind, base, len, caps)`: 0 when the window lies
//!   inside the caller's own grant (kind 0 MMIO, 1 DMA), `E_RIGHTS_DENIED`
//!   when it does not;
//! - syscall 9 `j_driver_irq(caps)`: the IRQ line granted to the caller, or
//!   `E_NOT_FOUND` when it holds none.
//!
//! `selftest()` proves the path on real QEMU devices: two ring-3 services bind
//! the two virtio-blk disks, each reaches its own BAR0 window and DMA window,
//! neither can touch the other device's MMIO, DMA outside a grant is refused,
//! only service 1 owns the IRQ line and a caller without `DRIVER_GRANT` is
//! refused. Every value is validated; a refused bind or grant returns a
//! negative errno and never panics.
use core::arch::global_asm;
use core::cell::UnsafeCell;
use crate::drivers;
use crate::priority;
use crate::ring3;
use crate::sched;
use j_drivers::{DeviceClass, DeviceId, DriverManifest, Hal, HalError};

/// Capability bit a ring-3 process must present to use the driver syscalls.
pub const CAP_DRIVER_GRANT: u32 = 0x0002_0000;
/// Driver bind syscall number.
pub const SYS_DRIVER_BIND: u64 = 7;
/// MMIO (0) / DMA (1) window check syscall number.
pub const SYS_DRIVER_CHECK: u64 = 8;
/// Granted IRQ line query syscall number.
pub const SYS_DRIVER_IRQ: u64 = 9;

const E_RIGHTS_DENIED: i64 = -3;
const E_NO_CAPABILITY: i64 = -11;
const E_OUT_OF_RANGE: i64 = -12;
const E_NOT_FOUND: i64 = -13;

const TOKEN_ONE: u64 = 0xA1;
const TOKEN_TWO: u64 = 0xB2;
const DMA_WINDOW_ONE: u64 = 0x1000_0000;
const DMA_WINDOW_TWO: u64 = 0x2000_0000;
const DMA_WINDOW_LEN: u64 = 0x10000;

static BARS: [u8; 1] = [0];
static DMA_ONE: [(u64, u64); 1] = [(DMA_WINDOW_ONE, DMA_WINDOW_LEN)];
static DMA_TWO: [(u64, u64); 1] = [(DMA_WINDOW_TWO, DMA_WINDOW_LEN)];

const MAX_SERVICES: usize = 4;

#[derive(Clone, Copy)]
struct ServiceSlot {
	active: bool,
	device: DeviceId,
	token: u64,
	has_irq: bool,
}

impl ServiceSlot {
	const EMPTY: ServiceSlot = ServiceSlot {
		active: false,
		device: DeviceId::new(0, 0, 0),
		token: 0,
		has_irq: false,
	};
}

struct Inner {
	hal: Hal,
	blocks: [DeviceId; 2],
	block_count: usize,
	slots: [ServiceSlot; MAX_SERVICES],
}

struct GlobalState(UnsafeCell<Inner>);
unsafe impl Sync for GlobalState {}

static STATE: GlobalState = GlobalState(UnsafeCell::new(Inner {
	hal: Hal::new(),
	blocks: [DeviceId::new(0, 0, 0); 2],
	block_count: 0,
	slots: [ServiceSlot::EMPTY; MAX_SERVICES],
}));

fn state() -> &'static mut Inner {
	unsafe { &mut *STATE.0.get() }
}

fn manifest_for(service: u32, token: u64, device: DeviceId, device_index: u64) -> DriverManifest {
	DriverManifest {
		service,
		token,
		device,
		class: DeviceClass::Block,
		mmio_bars: &BARS,
		irq: device_index == 0,
		dma_windows: if device_index == 0 { &DMA_ONE } else { &DMA_TWO },
		clocks: &[],
		power: &[],
		virtio: true,
	}
}

fn errno(error: HalError) -> i64 {
	match error {
		HalError::AccessDenied => E_RIGHTS_DENIED,
		HalError::WindowOutOfRange => E_OUT_OF_RANGE,
		HalError::NoSuchDevice | HalError::TableFull => E_NOT_FOUND,
		HalError::Grant(_)
		| HalError::DeviceBusy
		| HalError::ClassMismatch
		| HalError::UndeclaredWindow
		| HalError::InvalidDevice => E_RIGHTS_DENIED,
	}
}

fn service_index(pid: usize) -> Option<usize> {
	if pid < MAX_SERVICES {
		Some(pid)
	}
	else {
		None
	}
}

/// syscall 7: bind the manifest for `device_index` (0 or 1) as the calling
/// process's service. The service id is the pid and the token comes from the
/// kernel's table, so a process cannot claim another service or pick its own
/// authority.
pub fn sys_bind(pid: usize, device_index: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_DRIVER_GRANT == 0 {
		return E_NO_CAPABILITY;
	}
	let slot_index = match service_index(pid) {
		Some(index) => index,
		None => return E_OUT_OF_RANGE,
	};
	let inner = state();
	if device_index >= inner.block_count as u64 {
		return E_OUT_OF_RANGE;
	}
	if inner.slots[slot_index].active {
		return E_RIGHTS_DENIED;
	}
	let device = inner.blocks[device_index as usize];
	let token = if device_index == 0 { TOKEN_ONE } else { TOKEN_TWO };
	let manifest = manifest_for(pid as u32, token, device, device_index);
	match inner.hal.bind(&manifest) {
		Ok(_) => {
			inner.slots[slot_index] = ServiceSlot {
				active: true,
				device,
				token,
				has_irq: device_index == 0,
			};
			0
		}
		Err(error) => errno(error),
	}
}

/// syscall 8: check an MMIO (kind 0) or DMA (kind 1) window against the
/// caller's own grant.
pub fn sys_check(pid: usize, kind: u64, base: u64, len: u64, caps: u64) -> i64 {
	if caps as u32 & CAP_DRIVER_GRANT == 0 {
		return E_NO_CAPABILITY;
	}
	let slot_index = match service_index(pid) {
		Some(index) => index,
		None => return E_OUT_OF_RANGE,
	};
	let inner = state();
	let slot = inner.slots[slot_index];
	if !slot.active {
		return E_NOT_FOUND;
	}
	let result = match kind {
		0 => inner.hal.check_mmio_access(pid as u32, slot.token, base, len),
		1 => inner.hal.check_dma_access(pid as u32, slot.token, base, len),
		_ => return E_OUT_OF_RANGE,
	};
	match result {
		Ok(()) => 0,
		Err(error) => errno(error),
	}
}

/// syscall 9: the IRQ line granted to the caller's service, or `E_NOT_FOUND`
/// when it holds none (or the line does not route to it).
pub fn sys_irq(pid: usize, caps: u64) -> i64 {
	if caps as u32 & CAP_DRIVER_GRANT == 0 {
		return E_NO_CAPABILITY;
	}
	let slot_index = match service_index(pid) {
		Some(index) => index,
		None => return E_OUT_OF_RANGE,
	};
	let inner = state();
	let slot = inner.slots[slot_index];
	if !slot.active || !slot.has_irq {
		return E_NOT_FOUND;
	}
	match inner.hal.device_irq(slot.device) {
		Some(line) if inner.hal.irq_owner(line) == Some(pid as u32) => line as i64,
		_ => E_NOT_FOUND,
	}
}

global_asm!(
	r#"
.section .text

// Ring-3 driver service: rdi = data VA, rsi = device index, rdx = caps bits.
// Data page layout (u64 offsets): 0 bind result, 1 IRQ line, 2 own MMIO check,
// 3 other MMIO check, 4 DMA in check, 5 DMA out check, 7 spin counter;
// prefilled facts: 8 own BAR base, 9 own BAR len, 10 other BAR base,
// 11 other BAR len, 12 DMA base, 13 DMA len.
.p2align 4
.global j_driver_program
.global j_driver_program_end
j_driver_program:
    mov r12, rdi
    mov r13, rsi
    mov r14, rdx
    mov eax, 7
    mov rdi, r13
    mov rsi, r14
    xor edx, edx
    xor r10d, r10d
    int 0x80
    mov [r12 + 0], rax
    mov eax, 9
    mov rdi, r14
    xor esi, esi
    xor edx, edx
    xor r10d, r10d
    int 0x80
    mov [r12 + 8], rax
    mov eax, 8
    xor edi, edi
    mov rsi, [r12 + 64]
    mov rdx, [r12 + 72]
    mov r10, r14
    int 0x80
    mov [r12 + 16], rax
    mov eax, 8
    xor edi, edi
    mov rsi, [r12 + 80]
    mov rdx, [r12 + 88]
    mov r10, r14
    int 0x80
    mov [r12 + 24], rax
    mov eax, 8
    mov edi, 1
    mov rsi, [r12 + 96]
    mov rdx, [r12 + 104]
    mov r10, r14
    int 0x80
    mov [r12 + 32], rax
    mov eax, 8
    mov edi, 1
    mov rsi, [r12 + 96]
    add rsi, [r12 + 104]
    mov edx, 4096
    mov r10, r14
    int 0x80
    mov [r12 + 40], rax
.Ldriver_spin:
    inc qword ptr [r12 + 56]
    jmp .Ldriver_spin
j_driver_program_end:
"#
);

extern "C" {
	static j_driver_program: u8;
	static j_driver_program_end: u8;
}

fn program() -> &'static [u8] {
	unsafe {
		let start = core::ptr::addr_of!(j_driver_program) as u64;
		let end = core::ptr::addr_of!(j_driver_program_end) as u64;
		core::slice::from_raw_parts(start as *const u8, end.saturating_sub(start) as usize)
	}
}

fn read_written(pid: u32, index: usize) -> Option<u64> {
	let phys = ring3::data_frame(pid)?;
	Some(unsafe { core::ptr::read_volatile((phys as *const u64).add(index)) })
}

fn facts_for(own: (u64, u64), other: (u64, u64), dma: (u64, u64)) -> [u64; 16] {
	let mut facts = [0u64; 16];
	facts[8] = own.0;
	facts[9] = own.1;
	facts[10] = other.0;
	facts[11] = other.1;
	facts[12] = dma.0;
	facts[13] = dma.1;
	facts
}

fn facts_bytes(facts: &[u64; 16]) -> &[u8] {
	unsafe { core::slice::from_raw_parts(facts.as_ptr() as *const u8, facts.len() * 8) }
}

/// Run the ring-3 driver-service proof: two user-mode processes bind the two
/// virtio-blk devices through the driver syscalls and are checked from the
/// kernel's view of their data pages. Returns Ok when fewer than two virtio
/// block devices are present (nothing to prove on that boot).
pub fn selftest() -> Result<(), &'static str> {
	{
		let inner = state();
		inner.hal = Hal::new();
		inner.slots = [ServiceSlot::EMPTY; MAX_SERVICES];
		inner.block_count = 0;
	}
	let scan = {
		let inner = state();
		drivers::scan_into(&mut inner.hal)
	};
	if scan.block_count < 2 {
		return Ok(());
	}
	let one = scan.blocks[0];
	let two = scan.blocks[1];
	{
		let inner = state();
		inner.blocks = scan.blocks;
		inner.block_count = scan.block_count;
	}
	let (base_one, len_one) = state().hal.bar_window_of(one, 0).ok_or("device 1 BAR0 window")?;
	let (base_two, len_two) = state().hal.bar_window_of(two, 0).ok_or("device 2 BAR0 window")?;
	let irq_one = state().hal.device_irq(one).ok_or("device 1 IRQ line")?;

	crate::ring3::init();
	if !j_hal::x86::interrupts_enabled() {
		// The fast --drivers boot skips the selftest suite; bring up the PIT
		// timer here because the user services need timer preemption.
		crate::arch::init_interrupts();
	}
	if !j_hal::x86::interrupts_enabled() {
		return Err("interrupts are not running");
	}
	sched::sched().init_main(priority::PRIO_HOUSE);
	ring3::reset_processes();

	let facts_a = facts_for(
		(base_one, len_one),
		(base_two, len_two),
		(DMA_WINDOW_ONE, DMA_WINDOW_LEN),
	);
	let facts_b = facts_for(
		(base_two, len_two),
		(base_one, len_one),
		(DMA_WINDOW_TWO, DMA_WINDOW_LEN),
	);
	let caps = CAP_DRIVER_GRANT as u64;
	let thread_a = ring3::spawn_user(
		1,
		priority::PRIO_HOUSE,
		program(),
		facts_bytes(&facts_a),
		ring3::DATA_VA,
		0,
		caps,
	)?;
	let thread_b = ring3::spawn_user(
		2,
		priority::PRIO_HOUSE,
		program(),
		facts_bytes(&facts_b),
		ring3::DATA_VA,
		1,
		caps,
	)?;
	// Wait for both ring-3 services to finish their syscall sequence (their
	// spin counter at offset 7 becomes non-zero) instead of burning a long
	// fixed sleep: under heavy host load a fixed 120-tick window can take far
	// too long in wall time, while this returns as soon as the processes ran.
	let mut waited: u64 = 0;
	loop {
		let done_a = read_written(1, 7).unwrap_or(0) > 0;
		let done_b = read_written(2, 7).unwrap_or(0) > 0;
		if done_a && done_b {
			break;
		}
		if waited >= 600 {
			return Err("ring-3 driver services did not finish");
		}
		sched::sleep_until(sched::now_tick() + 2);
		waited += 2;
	}
	unsafe {
		j_hal::x86::cli();
	}
	let outcome = check_services(irq_one);
	{
		let s = sched::sched();
		s.threads[thread_a].state = sched::ThreadState::Done;
		s.threads[thread_b].state = sched::ThreadState::Done;
	}
	unsafe {
		j_hal::x86::sti();
	}
	outcome
}

fn check_services(irq_one: u16) -> Result<(), &'static str> {
	let denied = E_RIGHTS_DENIED as u64;
	// Service 1 (device 0): bound, owns the IRQ line, own MMIO/DMA allowed,
	// the other device's MMIO denied, DMA past the grant denied, banked a spin.
	if read_written(1, 0) != Some(0) {
		return Err("service 1 bind failed");
	}
	if read_written(1, 1) != Some(irq_one as u64) {
		return Err("service 1 IRQ line");
	}
	if read_written(1, 2) != Some(0) {
		return Err("service 1 own MMIO denied");
	}
	if read_written(1, 3) != Some(denied) {
		return Err("service 1 reached the other device MMIO");
	}
	if read_written(1, 4) != Some(0) {
		return Err("service 1 own DMA denied");
	}
	if read_written(1, 5) != Some(denied) {
		return Err("service 1 DMA outside the grant allowed");
	}
	if read_written(1, 7).unwrap_or(0) == 0 {
		return Err("service 1 never ran in ring 3");
	}
	// Service 2 (device 1): bound, holds no IRQ line, own MMIO/DMA allowed,
	// device 1's MMIO denied, DMA past its window denied, banked a spin.
	if read_written(2, 0) != Some(0) {
		return Err("service 2 bind failed");
	}
	if read_written(2, 1) != Some(E_NOT_FOUND as u64) {
		return Err("service 2 unexpectedly holds an IRQ line");
	}
	if read_written(2, 2) != Some(0) {
		return Err("service 2 own MMIO denied");
	}
	if read_written(2, 3) != Some(denied) {
		return Err("service 2 reached the other device MMIO");
	}
	if read_written(2, 4) != Some(0) {
		return Err("service 2 own DMA denied");
	}
	if read_written(2, 5) != Some(denied) {
		return Err("service 2 DMA outside the grant allowed");
	}
	if read_written(2, 7).unwrap_or(0) == 0 {
		return Err("service 2 never ran in ring 3");
	}
	// Authority: a check without DRIVER_GRANT is refused even with a bound service.
	if sys_check(1, 0, 0, 0x1000, 0) != E_NO_CAPABILITY {
		return Err("driver check without capability allowed");
	}
	// A service identity with no bind cannot use another's grants.
	if sys_check(3, 0, 0, 0x1000, CAP_DRIVER_GRANT as u64) != E_NOT_FOUND {
		return Err("unbound service used a grant");
	}
	Ok(())
}
