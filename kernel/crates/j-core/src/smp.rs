//! SMP after UP: the local APIC, INIT/SIPI bring-up of the application
//! processors and the per-CPU bookkeeping the scheduler and ring 3 need.
//!
//! The BSP runs the slice-0/1 UP kernel unchanged until `start_aps` is called
//! (the `smp` selftest). `start_aps` enables the local APIC, copies a small
//! 16-bit -> 32-bit -> 64-bit trampoline to `0x8000`, patches it with the
//! kernel PML4, the AP stack and the Rust entry address, and sends INIT then
//! SIPI to APIC id 1 (the QEMU `-smp 2` guest's second CPU). The AP enables
//! EFER.NXE, loads its own GDT/TSS (`ring3::init_cpu`), the shared IDT, and a
//! periodic local-APIC timer on vector 0x20 so the same timer ISR preempts
//! ring-3 threads on that CPU.
//!
//! `this_cpu` maps the local APIC id to a CPU index (0 = BSP, 1 = AP). The
//! scheduler keeps one `current` slot per CPU and the ring-3 switch hook sets
//! that CPU's TSS.RSP0 and CR3.
use core::arch::global_asm;
use core::ptr;
use core::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

use j_hal::x86;

use crate::sched::{self, MAX_CPUS};

/// Local APIC physical base (mapped uncached by `paging`).
pub const LAPIC_BASE: u64 = 0xFEE0_0000;
/// Physical page the AP real-mode trampoline is copied to (SIPI vector 0x08).
pub const TRAMPOLINE_ADDR: u64 = 0x8000;
/// Kernel stack bytes the AP boots on (also its idle thread's stack).
const AP_STACK_SIZE: usize = 16 * 1024;

const LAPIC_ID: u32 = 0x20;
const LAPIC_EOI: u32 = 0xB0;
const LAPIC_SVR: u32 = 0xF0;
const LAPIC_ICR_LO: u32 = 0x300;
const LAPIC_ICR_HI: u32 = 0x310;
const LAPIC_LVT_TIMER: u32 = 0x320;
const LAPIC_LVT_LINT0: u32 = 0x350;
const LAPIC_LVT_LINT1: u32 = 0x360;
const LAPIC_TIMER_INIT: u32 = 0x380;
const LAPIC_TIMER_DIV: u32 = 0x3E0;

const MSR_APIC_BASE: u32 = 0x1F;
const APIC_BASE_ENABLE: u64 = 1 << 11;
const APIC_BASE_BSP: u64 = 1 << 8;

/// Periodic local-APIC timer count at divide-by-16: ~100 Hz on QEMU's 1 GHz
/// APIC clock (the PIT drives the BSP; APs use this local timer).
const APIC_TIMER_COUNT: u32 = 625_000;

#[repr(align(16))]
#[allow(dead_code)]
struct CpuStack([u8; AP_STACK_SIZE]);

static mut AP_STACKS: [CpuStack; MAX_CPUS] = [CpuStack([0; AP_STACK_SIZE]), CpuStack([0; AP_STACK_SIZE])];

static ONLINE: [AtomicBool; MAX_CPUS] = [AtomicBool::new(false), AtomicBool::new(false)];
static AP_JUMP_ARMED: AtomicBool = AtomicBool::new(false);
static AP_JUMP_TOOK: AtomicBool = AtomicBool::new(false);
static AP_JUMP_ENTRY: AtomicU64 = AtomicU64::new(0);
static AP_JUMP_ARG: AtomicU64 = AtomicU64::new(0);
static AP_JUMP_STACK: AtomicU64 = AtomicU64::new(0);
static APIC_IDS: [AtomicU32; MAX_CPUS] = [AtomicU32::new(0xFFFF_FFFF), AtomicU32::new(0xFFFF_FFFF)];
static USER_TICKS: [AtomicU64; MAX_CPUS] = [AtomicU64::new(0), AtomicU64::new(0)];
static STARTED: AtomicBool = AtomicBool::new(false);

const UNKNOWN_APIC: u32 = 0xFFFF_FFFF;

extern "C" {
	static j_ap_trampoline_start: u8;
	static j_ap_trampoline_end: u8;
	static j_ap_slot_cr3: u8;
	static j_ap_slot_stack: u8;
	static j_ap_slot_entry: u8;
	static j_ap_slot_cpu: u8;
	static j_ap_far16_inline: u8;
	static j_ap_far32_inline: u8;
	static j_ap_pm32: u8;
	static j_ap_lm64: u8;
}

#[no_mangle]
pub extern "C" fn j_smp_ap_entry(cpu: u32) -> ! {
	let cpu = cpu as usize;
	crate::ring3::reinit_cpu(cpu);
	crate::arch::load_idt();
	unsafe {
		enable_lapic(cpu == 0);
		// Mask the PIC-delivered LINT0/LINT1; the AP uses its own timer.
		lapic_write(LAPIC_LVT_LINT0, 0x0001_0000);
		lapic_write(LAPIC_LVT_LINT1, 0x0001_0000);
		lapic_write(LAPIC_TIMER_DIV, 0x3); // divide by 16
		lapic_write(LAPIC_LVT_TIMER, 0x0002_0020); // periodic, vector 0x20
		lapic_write(LAPIC_TIMER_INIT, APIC_TIMER_COUNT);
	}
	if cpu < MAX_CPUS {
		ONLINE[cpu].store(true, Ordering::Release);
	}
	unsafe {
		x86::sti();
	}
	loop {
		x86::hlt();
	}
}

// The AP bring-up trampoline: real mode -> protected mode (PAE + long mode) ->
// 64-bit entry. Copied to TRAMPOLINE_ADDR (0x8000). The 96-byte header has a
// fixed layout so its literal addresses are known without symbol arithmetic:
//   +0x00 jmp short +0x5e (to 0x8060)   +0x08 slot_cr3  +0x10 slot_stack
//   +0x18 slot_entry  +0x20 slot_cpu    +0x28 far16    +0x2c far32
//   +0x30 gdtr (limit 31, base 0x8040)  +0x40 temp GDT (0x08/0x10/0x18)
global_asm!(
	r#"
.section .text
.global j_ap_trampoline_start
.global j_ap_trampoline_end
j_ap_trampoline_start:
    .byte 0xeb, 0x5e
    .zero 6
.global j_ap_slot_cr3
j_ap_slot_cr3:
    .quad 0
.global j_ap_slot_stack
j_ap_slot_stack:
    .quad 0
.global j_ap_slot_entry
j_ap_slot_entry:
    .quad 0
.global j_ap_slot_cpu
j_ap_slot_cpu:
    .long 0
    .long 0
j_ap_far16_pad:
    .long 0
j_ap_far32_pad:
    .long 0
j_ap_gdtr:
    .word 31
    .long 0x8040
    .zero 10
j_ap_gdt:
    .quad 0x0000000000000000
    .quad 0x00CF9A000000FFFF
    .quad 0x00CF92000000FFFF
    .quad 0x00AF9A000000FFFF

.code16
j_ap_code16:
    cli
    xor ax, ax
    mov ds, ax
    mov es, ax
    mov ss, ax
    lgdt [0x8030]
    mov eax, cr0
    or eax, 1
    mov cr0, eax
    .byte 0x66, 0xea
.global j_ap_far16_inline
j_ap_far16_inline:
    .long 0
    .word 0x0008

.code32
.global j_ap_pm32
j_ap_pm32:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    mov esp, 0x8F00
    mov eax, [0x8008]
    mov cr3, eax
    mov eax, cr4
    or eax, 0x20
    mov cr4, eax
    mov ecx, 0xC0000080
    rdmsr
    or eax, 0x100
    wrmsr
    mov eax, cr0
    or eax, 0x80000001
    mov cr0, eax
    .byte 0xea
.global j_ap_far32_inline
j_ap_far32_inline:
    .long 0
    .word 0x0018

.code64
.global j_ap_lm64
j_ap_lm64:
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov ss, ax
    lea rax, [rip + j_ap_slot_stack]
    mov rsp, qword ptr [rax]
    sub rsp, 32
    lea rax, [rip + j_ap_slot_cpu]
    mov ecx, dword ptr [rax]
    lea rax, [rip + j_ap_slot_entry]
    mov rax, qword ptr [rax]
    call rax
    ud2

.global j_ap_trampoline_end
j_ap_trampoline_end:
.code64
"#
);

unsafe fn lapic_read(reg: u32) -> u32 {
	ptr::read_volatile((LAPIC_BASE + reg as u64) as *const u32)
}

unsafe fn lapic_write(reg: u32, value: u32) {
	ptr::write_volatile((LAPIC_BASE + reg as u64) as *mut u32, value);
}

/// Read the local APIC id from the APIC's MMIO ID register.
pub fn apic_id() -> u32 {
	unsafe { lapic_read(LAPIC_ID) >> 24 }
}

/// Acknowledge the current local-APIC interrupt (harmless on a CPU whose
/// interrupt arrived through the legacy PIC).
pub fn lapic_eoi() {
	unsafe {
		lapic_write(LAPIC_EOI, 0);
	}
}

/// Mask the local-APIC timer on the calling (AP) CPU: called just before the
/// timer ISR leaves this kernel for a warm-handoff entry (hot reload H2).
pub fn silence_ap_interrupts() {
	unsafe {
		lapic_write(LAPIC_LVT_TIMER, 0x0001_0000);
	}
}

/// Arm the application processor's next timer tick to leave kernel A and jump
/// to `entry` with the win64 first argument `arg` on `stack_top` (hot reload
/// H2 warm handoff). The BSP keeps running as the watchdog.
pub fn arm_ap_jump(entry: u64, arg: u64, stack_top: u64) {
	AP_JUMP_ENTRY.store(entry, Ordering::Relaxed);
	AP_JUMP_ARG.store(arg, Ordering::Relaxed);
	AP_JUMP_STACK.store(stack_top, Ordering::Relaxed);
	AP_JUMP_ARMED.store(true, Ordering::Release);
}

/// Take the armed AP jump once; returns `(entry, arg, stack_top)` or None.
pub fn take_ap_jump() -> Option<(u64, u64, u64)> {
	if AP_JUMP_ARMED
		.compare_exchange(true, false, Ordering::AcqRel, Ordering::Relaxed)
		.is_ok()
	{
		AP_JUMP_TOOK.store(true, Ordering::Release);
		Some((
			AP_JUMP_ENTRY.load(Ordering::Relaxed),
			AP_JUMP_ARG.load(Ordering::Relaxed),
			AP_JUMP_STACK.load(Ordering::Relaxed),
		))
	}
	else {
		None
	}
}

/// True once an armed AP jump has been taken.
pub fn ap_jump_took() -> bool {
	AP_JUMP_TOOK.load(Ordering::Acquire)
}

/// Reset the application processor with INIT/SIPI so it re-enters this kernel
/// after a rolled-back live swap (the trampoline at 0x8000 is still stamped).
pub fn restart_ap() -> bool {
	let target = APIC_IDS[1].load(Ordering::Relaxed);
	if target == UNKNOWN_APIC {
		return false;
	}
	AP_JUMP_ARMED.store(false, Ordering::Release);
	AP_JUMP_TOOK.store(false, Ordering::Release);
	send_ipi(target, 0x0000_4500);
	pause_cycles(50_000_000);
	send_ipi(target, 0x0000_4608);
	pause_cycles(50_000_000);
	true
}

/// CPU index of the calling CPU (0 = BSP, 1 = AP).
pub fn this_cpu() -> usize {
	let id = apic_id();
	for c in 0..MAX_CPUS {
		if APIC_IDS[c].load(Ordering::Relaxed) == id {
			return c;
		}
	}
	0
}

/// Number of CPUs whose AP has finished bring-up (BSP counts once `init_bsp`
/// has run).
pub fn online_count() -> u32 {
	let mut count = 0;
	for c in 0..MAX_CPUS {
		if ONLINE[c].load(Ordering::Acquire) {
			count += 1;
		}
	}
	count
}

/// Record that a user thread was ticked (preempted) on `cpu`.
pub fn note_user_tick(cpu: usize) {
	if cpu < MAX_CPUS {
		USER_TICKS[cpu].fetch_add(1, Ordering::Relaxed);
	}
}

/// User-mode timer ticks counted on `cpu`.
pub fn user_ticks(cpu: usize) -> u64 {
	if cpu < MAX_CPUS {
		USER_TICKS[cpu].load(Ordering::Relaxed)
	}
	else {
		0
	}
}

unsafe fn enable_lapic(bsp: bool) {
	let base = (LAPIC_BASE as u64) | APIC_BASE_ENABLE | if bsp { APIC_BASE_BSP } else { 0 };
	x86::wrmsr(MSR_APIC_BASE, base);
	lapic_write(LAPIC_SVR, 0x1FF);
}

/// Register the BSP with the local APIC and the CPU tables.
pub fn init_bsp() {
	if APIC_IDS[0].load(Ordering::Relaxed) == UNKNOWN_APIC {
		unsafe {
			enable_lapic(true);
		}
		let id = apic_id();
		APIC_IDS[0].store(id, Ordering::SeqCst);
		ONLINE[0].store(true, Ordering::Release);
	}
}

fn pause_cycles(cycles: u64) {
	let start = x86::rdtsc();
	while x86::rdtsc().wrapping_sub(start) < cycles {
		x86::pause();
	}
}

fn send_ipi(target: u32, icr_low: u32) {
	unsafe {
		// Wait for any previous delivery to finish (bit 12 = send pending).
		let mut spins = 0;
		while lapic_read(LAPIC_ICR_LO) & (1 << 12) != 0 && spins < 1_000_000 {
			spins += 1;
			x86::pause();
		}
		lapic_write(LAPIC_ICR_HI, target << 24);
		lapic_write(LAPIC_ICR_LO, icr_low);
		let mut spins = 0;
		while lapic_read(LAPIC_ICR_LO) & (1 << 12) != 0 && spins < 1_000_000 {
			spins += 1;
			x86::pause();
		}
	}
}

fn idle_ap_entry() {}

/// Give CPU `cpu` a scheduler slot for its idle loop and mark it online, so a
/// timer tick there can switch the AP to a ready user thread.
fn prepare_ap_idle(cpu: usize) {
	sched::lock();
	{
		let s = sched::sched();
		if let Some(slot) = s.spawn_simulated(idle_ap_entry, crate::priority::PRIO_IDLE, 0) {
			let t = &mut s.threads[slot];
			t.saved_rsp = 0;
			t.state = crate::sched::ThreadState::Running;
			s.current[cpu] = slot;
			s.idle[cpu] = slot;
			s.cpu_online[cpu] = true;
			let online = online_count() + 1;
			s.cpus = online as u64;
		}
	}
	sched::unlock();
}

/// Bring up every AP this build describes (CPU 1 on the `-smp 2` QEMU guest).
/// Returns the number of online CPUs. Idempotent.
pub fn start_aps() -> u32 {
	init_bsp();
	if STARTED.swap(true, Ordering::SeqCst) {
		return online_count();
	}
	if MAX_CPUS < 2 || online_count() >= MAX_CPUS as u32 {
		return online_count();
	}
	unsafe {
		let start = ptr::addr_of!(j_ap_trampoline_start) as u64;
		let end = ptr::addr_of!(j_ap_trampoline_end) as u64;
		let len = end.saturating_sub(start) as usize;
		if len == 0 || len > 0x800 {
			return online_count();
		}
		ptr::copy_nonoverlapping(start as *const u8, TRAMPOLINE_ADDR as *mut u8, len);
		let patched = |sym: u64| TRAMPOLINE_ADDR + sym.saturating_sub(start);
		ptr::write_volatile(
			patched(ptr::addr_of!(j_ap_slot_cr3) as u64) as *mut u64,
			crate::ring3::kernel_root(),
		);
		let stack_top = (ptr::addr_of_mut!(AP_STACKS) as u64 + AP_STACK_SIZE as u64) & !0xF;
		ptr::write_volatile(
			patched(ptr::addr_of!(j_ap_slot_stack) as u64) as *mut u64,
			stack_top,
		);
		ptr::write_volatile(
			patched(ptr::addr_of!(j_ap_slot_entry) as u64) as *mut u64,
			j_smp_ap_entry as *const () as u64,
		);
		ptr::write_volatile(patched(ptr::addr_of!(j_ap_slot_cpu) as u64) as *mut u32, 1u32);
		let far16 = TRAMPOLINE_ADDR
			+ (ptr::addr_of!(j_ap_pm32) as u64).saturating_sub(start);
		ptr::write_unaligned(
			patched(ptr::addr_of!(j_ap_far16_inline) as u64) as *mut u32,
			far16 as u32,
		);
		let far32 = TRAMPOLINE_ADDR
			+ (ptr::addr_of!(j_ap_lm64) as u64).saturating_sub(start);
		ptr::write_unaligned(
			patched(ptr::addr_of!(j_ap_far32_inline) as u64) as *mut u32,
			far32 as u32,
		);

		let bsp = apic_id();
		let target = (bsp + 1) & 0xFF;
		// Publish the AP's APIC id before it starts ticking: `this_cpu` maps it.
		APIC_IDS[1].store(target, Ordering::SeqCst);
		prepare_ap_idle(1);

		send_ipi(target, 0x0000_4500); // INIT, level assert
		pause_cycles(50_000_000);
		send_ipi(target, 0x0000_4608); // SIPI, vector 8 (0x8000)
		for _ in 0..1000 {
			if ONLINE[1].load(Ordering::Acquire) {
				break;
			}
			pause_cycles(1_000_000);
		}
		if !ONLINE[1].load(Ordering::Acquire) {
			send_ipi(target, 0x0000_4608);
			for _ in 0..1000 {
				if ONLINE[1].load(Ordering::Acquire) {
					break;
				}
				pause_cycles(1_000_000);
			}
		}
	}
	if ONLINE[1].load(Ordering::Acquire) {
		sched::lock();
		sched::sched().cpus = online_count() as u64;
		sched::unlock();
	}
	online_count()
}
