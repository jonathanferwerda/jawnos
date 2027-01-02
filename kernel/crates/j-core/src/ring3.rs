//! Ring-3 user mode: our own GDT + TSS, per-process user address spaces, the
//! `int 0x80` syscall path and the two small user programs the slice-1
//! self-test runs (`docs/j-kernel.md` slice 1).
//!
//! Slice 0 ran on the firmware GDT. Ring 3 needs our own selectors: kernel
//! code/data 0x08/0x10, user code/data 0x18/0x20 (with RPL 3 they are 0x1B and
//! 0x23) and a 64-bit TSS at 0x28 whose RSP0 is the kernel entry stack of the
//! user thread currently on the CPU. The scheduler (`sched.rs`) is unchanged:
//! `spawn_user` takes a scheduler slot through `spawn_simulated` and installs
//! an iretq frame that drops to CPL 3, while `on_thread_switch` runs after
//! every context switch to set CR3 and TSS.RSP0.
//!
//! Syscalls are vector 0x80 (DPL 3 interrupt gate): RAX is the number, RDI,
//! RSI, RDX and R10 are the arguments, and the handler writes the result back
//! into the saved RAX. A capability is a small handle in the calling process's
//! table (`ipc.rs`), so a user program can name only what it was granted; the
//! kernel validates the handle, the right and the user pointer on every call.
//! Syscall 6 is Slice 9's `j_sched_set_priority`, which the scheduler's
//! `PRIORITY_GRANT` policy (`sched::sys_sched_set_priority`) enforces.
//! Syscalls 7-9 are the slice-3 ring-3 driver service (`driver_service.rs`);
//! syscalls 10-13 are the slice-4 network service (`net_service.rs`).
use core::arch::global_asm;
use core::cell::UnsafeCell;
use core::ptr;
use core::sync::atomic::{AtomicU64, Ordering};

use j_hal::x86;

use crate::frame::{self, FRAME_SIZE};
use crate::ipc::{Ipc, IpcError};
use crate::paging::{AddressSpace, PTE_NX, PTE_USER, PTE_WRITE};
use crate::priority;
use crate::sched::{self, ThreadState};

/// Kernel code selector loaded by `init`.
pub const KERNEL_CS: u16 = 0x08;
/// Kernel data selector.
pub const KERNEL_DS: u16 = 0x10;
/// User code selector at ring 3 (`0x18 | 3`).
pub const USER_CS: u16 = 0x1B;
/// User data/stack selector at ring 3 (`0x20 | 3`).
pub const USER_DS: u16 = 0x23;
/// 64-bit TSS selector.
pub const TSS_SEL: u16 = 0x28;
/// IDT vector for `int 0x80`.
pub const SYSCALL_VECTOR: u64 = 0x80;

/// Syscall number: give up the CPU to another runnable thread.
pub const SYS_YIELD: u64 = 0;
/// Syscall number: send 3 words on a handle (`rdi` handle, `rsi/rdx/r10` words).
pub const SYS_SEND: u64 = 1;
/// Syscall number: send a delegated capability plus one word (`rdi` handle,
/// `rsi` capability handle, `rdx` rights, `r10` word).
pub const SYS_SEND_CAP: u64 = 2;
/// Syscall number: receive one message (`rdi` handle, `rsi` user out pointer,
/// four qwords: three payload words and the delegated handle or -1).
pub const SYS_RECV: u64 = 3;
/// Syscall number: `j_sched_set_priority` (`rdi` target thread, `rsi` JPN,
/// `r10` caller capability bits). Returns the accepted JPN.
pub const SYS_SCHED_SET_PRIORITY: u64 = 6;
/// Driver service: bind a HAL manifest for the caller's device.
pub const SYS_DRIVER_BIND: u64 = 7;
/// Driver service: check an MMIO (0) or DMA (1) window against the caller's grant.
pub const SYS_DRIVER_CHECK: u64 = 8;
/// Driver service: the IRQ line granted to the caller.
pub const SYS_DRIVER_IRQ: u64 = 9;
/// Net service: bind the caller's virtio-net driver device.
pub const SYS_NET_BIND: u64 = 10;
/// Net service: open a capability-gated UDP socket endpoint.
pub const SYS_NET_SOCKET: u64 = 11;
/// Net service: receive one datagram into a user buffer.
pub const SYS_NET_RECV: u64 = 12;
/// Net service: transmit one UDP reply built from a user buffer.
pub const SYS_NET_SEND: u64 = 13;
/// Display mechanism: write the surface facts (width, height, stride, format,
/// fb_va) to the caller's data page (`rdi` user out pointer, `rsi` caps).
pub const SYS_DISPLAY_INFO: u64 = 14;
/// Display mechanism: flip the caller's damage rectangles to the scanout
/// (`rdi` rects pointer, `rsi` count, `rdx` caps).
pub const SYS_DISPLAY_FLIP: u64 = 15;
/// Input mechanism: pop one event into the caller's data page (`rdi` user out
/// pointer, `rsi` caps).
pub const SYS_INPUT_READ: u64 = 16;
/// Media mechanism: register an endpoint owned by the calling service.
pub const SYS_MEDIA_ENDPOINT: u64 = 17;
/// Media mechanism: connect two endpoints the caller owns.
pub const SYS_MEDIA_CONNECT: u64 = 18;
/// Media mechanism: create a buffer descriptor owned by the caller.
pub const SYS_MEDIA_BUFFER: u64 = 19;
/// Media mechanism: route the caller's buffer along its edge.
pub const SYS_MEDIA_ROUTE: u64 = 20;
/// Media mechanism: check the caller's delegated read grant for a buffer.
pub const SYS_MEDIA_CHECK: u64 = 21;
/// Media mechanism: create the caller's audio DMA ring.
pub const SYS_MEDIA_RING: u64 = 22;
/// Media mechanism: queue frames in the caller's audio DMA ring.
pub const SYS_MEDIA_RING_PUSH: u64 = 23;
/// Media mechanism: grant a capture device through the permission gate.
pub const SYS_MEDIA_CAPTURE: u64 = 24;

/// Negative syscall results (returned in RAX as a two's-complement u64).
pub const E_INVALID_CAPABILITY: i64 = -2;
/// The capability lacks the right the call needs.
pub const E_RIGHTS_DENIED: i64 = -3;
/// Unknown syscall number.
pub const E_UNKNOWN_SYSCALL: i64 = -10;
/// A priority request needs `PRIORITY_GRANT`.
pub const E_NO_CAPABILITY: i64 = -11;
/// The requested JPN is not 0-99.
pub const E_OUT_OF_RANGE: i64 = -12;
/// The target thread slot does not exist.
pub const E_NOT_FOUND: i64 = -13;

/// User VAs live in PML4 slot 1 so the kernel identity map (slot 0, shared
/// supervisor-only) never collides with a user mapping.
pub const USER_BASE: u64 = 0x0000_0080_0000_0000;
/// One readable/executable user code page.
pub const CODE_VA: u64 = USER_BASE + 0x40_0000;
/// One writable user data page.
pub const DATA_VA: u64 = USER_BASE + 0x40_1000;
/// One writable, non-executable user stack page.
pub const STACK_VA: u64 = USER_BASE + 0x40_3000;
/// Highest user virtual address (exclusive): the end of PML4 slot 1.
pub const USER_LIMIT: u64 = USER_BASE + 0x0000_0080_0000_0000;

/// Processes the user table can describe.
const MAX_USER_PROCS: usize = 4;
/// Kernel entry stack bytes per user process (used by interrupts and syscalls).
const USER_STACK_SIZE: usize = 16 * 1024;

#[derive(Clone, Copy)]
struct UserProc {
	active: bool,
	root: u64,
	code_phys: u64,
	data_phys: u64,
	kstack_top: u64,
	thread: usize,
}

impl UserProc {
	const EMPTY: UserProc = UserProc {
		active: false,
		root: 0,
		code_phys: 0,
		data_phys: 0,
		kstack_top: 0,
		thread: 0,
	};
}

#[repr(align(16))]
#[derive(Clone, Copy)]
struct UserStack([u8; USER_STACK_SIZE]);

struct Ring3Inner {
	procs: [UserProc; MAX_USER_PROCS],
	stacks: [UserStack; MAX_USER_PROCS],
}

struct Ring3(UnsafeCell<Ring3Inner>);
unsafe impl Sync for Ring3 {}

static RING3: Ring3 = Ring3(UnsafeCell::new(Ring3Inner {
	procs: [UserProc::EMPTY; MAX_USER_PROCS],
	stacks: [
		UserStack([0; USER_STACK_SIZE]),
		UserStack([0; USER_STACK_SIZE]),
		UserStack([0; USER_STACK_SIZE]),
		UserStack([0; USER_STACK_SIZE]),
	],
}));

fn inner() -> &'static mut Ring3Inner {
	unsafe { &mut *RING3.0.get() }
}

struct GlobalIpc(UnsafeCell<Ipc>);
unsafe impl Sync for GlobalIpc {}

static IPC: GlobalIpc = GlobalIpc(UnsafeCell::new(Ipc::new()));

/// The kernel's one capability IPC table (used by the ring-3 syscalls).
pub fn ipc() -> &'static mut Ipc {
	unsafe { &mut *IPC.0.get() }
}

#[repr(align(16))]
#[derive(Clone, Copy)]
#[allow(dead_code)]
struct TssStorage([u8; 104]);

use crate::sched::MAX_CPUS;

static mut GDT: [[u64; 7]; MAX_CPUS] = [[0; 7]; MAX_CPUS];
static mut TSS: [TssStorage; MAX_CPUS] = [TssStorage([0; 104]); MAX_CPUS];
static mut ENTRY_STACK: [[u8; 4096]; MAX_CPUS] = [[0; 4096]; MAX_CPUS];
static mut INITED: [bool; MAX_CPUS] = [false; MAX_CPUS];
static KERNEL_ROOT: AtomicU64 = AtomicU64::new(0);

const MSR_EFER: u32 = 0xC000_0080;
const EFER_NXE: u64 = 1 << 11;

extern "C" {
	fn j_ring3_load_gdt(ptr: *const u8);
	fn j_ring3_ltr();
	static j_user_program_a: u8;
	static j_user_program_a_end: u8;
	static j_user_program_b: u8;
	static j_user_program_b_end: u8;
	static j_user_program_spin: u8;
	static j_user_program_spin_end: u8;
}

// GDT load / TSS load and the two user programs. The user programs are pure
// position-independent machine code copied into a user code page; they touch
// only registers, immediates and the data page pointer passed in a register,
// so their relative jumps stay valid wherever the page is mapped.
global_asm!(
	r#"
.section .text
.global j_ring3_load_gdt
j_ring3_load_gdt:
    lgdt [rcx]
    mov ax, 0x10
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    mov ss, ax
    lea rax, [rip + .Lj_ring3_cs]
    push 0x08
    push rax
    retfq
.Lj_ring3_cs:
    ret

.global j_ring3_ltr
j_ring3_ltr:
    mov ax, 0x28
    ltr ax
    ret

.p2align 4
.global j_user_program_a
.global j_user_program_a_end
j_user_program_a:
    mov r12, rdx
    mov r13, rdi
    mov r14, rsi
    mov eax, 2
    mov rdi, r13
    mov rsi, r14
    mov edx, 1
    mov r10d, 0x1111
    int 0x80
    mov [r12 + 0], rax
.La_recv:
    mov eax, 3
    mov rdi, r14
    lea rsi, [r12 + 16]
    int 0x80
    mov [r12 + 8], rax
    cmp rax, -6
    je .La_recv
.La_spin:
    inc qword ptr [r12 + 48]
    jmp .La_spin
j_user_program_a_end:

.p2align 4
.global j_user_program_b
.global j_user_program_b_end
j_user_program_b:
    mov r12, rsi
    mov r13, rdi
.Lb_recv:
    mov eax, 3
    mov rdi, r13
    mov rsi, r12
    int 0x80
    mov [r12 + 32], rax
    cmp rax, -6
    je .Lb_recv
    mov eax, 3
    mov rdi, [r12 + 24]
    lea rsi, [r12 + 128]
    int 0x80
    mov [r12 + 40], rax
    mov eax, 1
    mov edi, 7
    mov esi, 0
    mov edx, 0
    mov r10d, 0
    int 0x80
    mov [r12 + 48], rax
    mov eax, 1
    mov rdi, [r12 + 24]
    mov esi, 0xAAAA
    mov edx, 0xBBBB
    mov r10d, 0xCCCC
    int 0x80
    mov [r12 + 56], rax
    mov eax, 0
    int 0x80
    mov [r12 + 64], rax
    mov eax, 6
    mov edi, 0
    mov esi, 10
    xor r10d, r10d
    int 0x80
    mov [r12 + 80], rax
    mov eax, 6
    mov edi, 0
    mov esi, 30
    mov r10d, 0x10000
    int 0x80
    mov [r12 + 88], rax
    mov eax, 6
    mov edi, 11
    mov esi, 30
    xor r10d, r10d
    int 0x80
    mov [r12 + 96], rax
.Lb_spin:
    inc qword ptr [r12 + 72]
    jmp .Lb_spin
j_user_program_b_end:

.p2align 4
.global j_user_program_spin
.global j_user_program_spin_end
j_user_program_spin:
    mov r12, rdi
.Ls_spin:
    inc qword ptr [r12]
    jmp .Ls_spin
j_user_program_spin_end:
"#
);

/// Program A's bytes: `rdi` = send handle, `rsi` = reply handle, `rdx` = data VA.
pub fn user_program_a() -> &'static [u8] {
	unsafe {
		let start = ptr::addr_of!(j_user_program_a) as u64;
		let end = ptr::addr_of!(j_user_program_a_end) as u64;
		core::slice::from_raw_parts(start as *const u8, end.saturating_sub(start) as usize)
	}
}

/// Program B's bytes: `rdi` = receive handle, `rsi` = data VA.
pub fn user_program_b() -> &'static [u8] {
	unsafe {
		let start = ptr::addr_of!(j_user_program_b) as u64;
		let end = ptr::addr_of!(j_user_program_b_end) as u64;
		core::slice::from_raw_parts(start as *const u8, end.saturating_sub(start) as usize)
	}
}

/// The spin program's bytes: `rdi` = data VA; it increments `[rdi]` forever in
/// ring 3 (used by the SMP selftest to keep both CPUs busy in user mode).
pub fn user_program_spin() -> &'static [u8] {
	unsafe {
		let start = ptr::addr_of!(j_user_program_spin) as u64;
		let end = ptr::addr_of!(j_user_program_spin_end) as u64;
		core::slice::from_raw_parts(start as *const u8, end.saturating_sub(start) as usize)
	}
}

fn build_gdt(cpu: usize) -> [u64; 7] {
	let mut g = [0u64; 7];
	// 0x08: 64-bit kernel code (DPL 0).
	g[1] = 0x00AF_9A00_0000_FFFF;
	// 0x10: kernel data (DPL 0).
	g[2] = 0x00CF_9200_0000_FFFF;
	// 0x18: 64-bit user code (DPL 3 -> selector 0x1B).
	g[3] = 0x00AF_FA00_0000_FFFF;
	// 0x20: user data/stack (DPL 3 -> selector 0x23).
	g[4] = 0x00CF_F200_0000_FFFF;
	// 0x28: 64-bit available TSS (two 8-byte halves) for this CPU.
	let base = unsafe { (ptr::addr_of!(TSS) as *const TssStorage).add(cpu) as u64 };
	let limit: u64 = 103;
	g[5] = (limit & 0xFFFF)
		| ((base & 0xFF_FFFF) << 16)
		| (0x89u64 << 40)
		| (((limit >> 16) & 0xF) << 48)
		| (((base >> 24) & 0xFF) << 56);
	g[6] = base >> 32;
	g
}

fn set_rsp0(cpu: usize, value: u64) {
	unsafe {
		let tss = (ptr::addr_of_mut!(TSS) as *mut TssStorage).add(cpu) as *mut u8;
		ptr::write_unaligned(tss.add(4) as *mut u64, value);
	}
}

unsafe fn enable_nxe() {
	let efer = x86::rdmsr(MSR_EFER);
	if efer & EFER_NXE == 0 {
		x86::wrmsr(MSR_EFER, efer | EFER_NXE);
	}
}

/// Force-load the per-CPU GDT/TSS, enable EFER.NXE and point TSS.RSP0 at the
/// per-CPU entry stack. Used on first bring-up and when an AP restarts into
/// this kernel after a rolled-back live swap (`smp::j_smp_ap_entry`).
pub fn reinit_cpu(cpu: usize) {
	if cpu >= MAX_CPUS {
		return;
	}
	unsafe {
		enable_nxe();
		let entries = build_gdt(cpu);
		let table = (ptr::addr_of_mut!(GDT) as *mut [u64; 7]).add(cpu);
		ptr::write_volatile(table, entries);
		let tss = (ptr::addr_of_mut!(TSS) as *mut TssStorage).add(cpu) as *mut u8;
		ptr::write_unaligned(tss.add(102) as *mut u16, 104);
		let stack_base = (ptr::addr_of!(ENTRY_STACK) as *const [u8; 4096]).add(cpu) as u64;
		let stack_top = (stack_base + 4096) & !0xF;
		set_rsp0(cpu, stack_top);
		#[repr(C, packed)]
		struct GdtPointer {
			limit: u16,
			base: u64,
		}
		let gp = GdtPointer {
			limit: 55,
			base: ptr::addr_of!(GDT) as u64 + (cpu as u64) * 56,
		};
		j_ring3_load_gdt(&gp as *const GdtPointer as *const u8);
		j_ring3_ltr();
		INITED[cpu] = true;
	}
}

/// Build and load the kernel GDT + TSS for `cpu`, turn on EFER.NXE for the
/// user pages' no-execute bit and point its TSS.RSP0 at the per-CPU entry
/// stack. Idempotent per CPU; the BSP calls it through `init`, an AP through
/// `smp::j_smp_ap_entry`.
pub fn init_cpu(cpu: usize) {
	if cpu >= MAX_CPUS {
		return;
	}
	let already = unsafe { INITED[cpu] };
	if !already {
		reinit_cpu(cpu);
	}
}

/// Build and load the BSP's GDT + TSS, register the BSP with the local APIC
/// and remember the kernel identity PML4 root for address-space switches.
/// Call after `install_kernel_identity`.
pub fn init() {
	crate::smp::init_bsp();
	init_cpu(0);
	if KERNEL_ROOT.load(Ordering::SeqCst) == 0 {
		let root = unsafe { x86::read_cr3() };
		KERNEL_ROOT.store(root, Ordering::SeqCst);
	}
}

/// The kernel identity-map PML4 root (0 before `init`).
pub fn kernel_root() -> u64 {
	KERNEL_ROOT.load(Ordering::SeqCst)
}

/// Forget every user process entry (the selftest starts from a clean table).
pub fn reset_processes() {
	let state = inner();
	for p in state.procs.iter_mut() {
		*p = UserProc::EMPTY;
	}
}

fn user_never_runs() {}

fn build_user_frame(
	kstack_top: u64,
	entry: u64,
	user_rsp: u64,
	arg0: u64,
	arg1: u64,
	arg2: u64,
) -> u64 {
	let frame = kstack_top - (sched::FRAME_QWORDS as u64) * 8;
	unsafe {
		let p = frame as *mut u64;
		for i in 0..sched::FRAME_QWORDS {
			ptr::write_volatile(p.add(i), 0);
		}
		ptr::write_volatile(p.add(8), arg0); // rdi
		ptr::write_volatile(p.add(9), arg1); // rsi
		ptr::write_volatile(p.add(12), arg2); // rdx
		ptr::write_volatile(p.add(15), entry); // rip
		ptr::write_volatile(p.add(16), USER_CS as u64);
		ptr::write_volatile(p.add(17), 0x202);
		ptr::write_volatile(p.add(18), user_rsp);
		ptr::write_volatile(p.add(19), USER_DS as u64);
	}
	frame
}

/// Map a user address space and scheduler thread for `pid`: code at `CODE_VA`
/// (user RX), data at `DATA_VA` (user RW, NX) and a stack at `STACK_VA`
/// (user RW, NX). The thread starts at CPL 3 with `rdi/rsi/rdx` = the args.
pub fn spawn_user(
	pid: u32,
	priority: u8,
	code: &[u8],
	data: &[u8],
	arg0: u64,
	arg1: u64,
	arg2: u64,
) -> Result<usize, &'static str> {
	if pid == 0 || pid as usize >= MAX_USER_PROCS {
		return Err("bad user pid");
	}
	if code.is_empty() || code.len() as u64 > FRAME_SIZE || data.len() as u64 > FRAME_SIZE {
		return Err("user image too large");
	}
	init();
	let slot = pid as usize;
	if inner().procs[slot].active {
		return Err("user process slot in use");
	}
	let kroot = kernel_root();
	if kroot == 0 {
		return Err("no kernel paging root");
	}
	let frames = frame::global();
	let mut space = AddressSpace::new(frames).map_err(|_| "address space")?;
	space.share_kernel_half(kroot);

	let code_phys = frames.alloc_zeroed().ok_or("code frame")?;
	unsafe {
		ptr::copy_nonoverlapping(code.as_ptr(), code_phys as *mut u8, code.len());
	}
	space
		.map_page(frames, CODE_VA, code_phys, PTE_USER)
		.map_err(|_| "map code")?;

	let data_phys = frames.alloc_zeroed().ok_or("data frame")?;
	if !data.is_empty() {
		unsafe {
			ptr::copy_nonoverlapping(data.as_ptr(), data_phys as *mut u8, data.len());
		}
	}
	space
		.map_page(frames, DATA_VA, data_phys, PTE_USER | PTE_WRITE | PTE_NX)
		.map_err(|_| "map data")?;

	let stack_phys = frames.alloc_zeroed().ok_or("stack frame")?;
	space
		.map_page(frames, STACK_VA, stack_phys, PTE_USER | PTE_WRITE | PTE_NX)
		.map_err(|_| "map stack")?;

	let stack_base = &inner().stacks[slot].0 as *const u8 as u64;
	let kstack_top = (stack_base + USER_STACK_SIZE as u64) & !0xF;
	let user_rsp = STACK_VA + FRAME_SIZE - 16;
	let frame = build_user_frame(kstack_top, CODE_VA, user_rsp, arg0, arg1, arg2);

	let thread = sched::sched()
		.spawn_simulated(user_never_runs, priority::clamp(priority), pid)
		.ok_or("scheduler slots full")?;
	{
		let s = sched::sched();
		s.threads[thread].saved_rsp = frame;
		s.threads[thread].process = pid;
	}
	inner().procs[slot] = UserProc {
		active: true,
		root: space.root(),
		code_phys,
		data_phys,
		kstack_top,
		thread,
	};
	Ok(thread)
}

fn elf_error(error: crate::elf::ElfError) -> &'static str {
	match error {
		crate::elf::ElfError::TooSmall => "elf too small",
		crate::elf::ElfError::BadFormat => "elf bad format",
		crate::elf::ElfError::BadHeader => "elf bad header",
		crate::elf::ElfError::BadSegment => "elf bad segment",
		crate::elf::ElfError::MapFailed => "elf map failed",
	}
}

/// Load an ELF64 ET_EXEC image into a fresh user address space and start it in
/// ring 3 at the image's entry point. Every PT_LOAD segment and the entry must
/// lie inside the user window (`USER_BASE`..`USER_LIMIT`) and clear of the
/// data and stack pages; a data page at `DATA_VA` and a stack at `STACK_VA`
/// (both user RW, NX) are then mapped as for `spawn_user`, and `rdi/rsi/rdx`
/// carry the args.
pub fn spawn_elf(
	pid: u32,
	priority: u8,
	image: &[u8],
	arg0: u64,
	arg1: u64,
	arg2: u64,
) -> Result<usize, &'static str> {
	if pid == 0 || pid as usize >= MAX_USER_PROCS {
		return Err("bad user pid");
	}
	init();
	let slot = pid as usize;
	if inner().procs[slot].active {
		return Err("user process slot in use");
	}
	let kroot = kernel_root();
	if kroot == 0 {
		return Err("no kernel paging root");
	}
	let frames = frame::global();
	let mut space = AddressSpace::new(frames).map_err(|_| "address space")?;
	space.share_kernel_half(kroot);
	let loaded = crate::elf::load_elf_in(frames, &mut space, image, true, USER_BASE, USER_LIMIT)
		.map_err(elf_error)?;
	let overlaps_data = DATA_VA < loaded.end && DATA_VA + FRAME_SIZE > loaded.start;
	let overlaps_stack = STACK_VA < loaded.end && STACK_VA + FRAME_SIZE > loaded.start;
	if overlaps_data || overlaps_stack {
		return Err("elf overlaps the user data or stack page");
	}
	let data_phys = frames.alloc_zeroed().ok_or("data frame")?;
	space
		.map_page(frames, DATA_VA, data_phys, PTE_USER | PTE_WRITE | PTE_NX)
		.map_err(|_| "map data")?;
	let stack_phys = frames.alloc_zeroed().ok_or("stack frame")?;
	space
		.map_page(frames, STACK_VA, stack_phys, PTE_USER | PTE_WRITE | PTE_NX)
		.map_err(|_| "map stack")?;
	let stack_base = &inner().stacks[slot].0 as *const u8 as u64;
	let kstack_top = (stack_base + USER_STACK_SIZE as u64) & !0xF;
	let user_rsp = STACK_VA + FRAME_SIZE - 16;
	let frame = build_user_frame(kstack_top, loaded.entry, user_rsp, arg0, arg1, arg2);
	let thread = sched::sched()
		.spawn_simulated(user_never_runs, priority::clamp(priority), pid)
		.ok_or("scheduler slots full")?;
	{
		let s = sched::sched();
		s.threads[thread].saved_rsp = frame;
		s.threads[thread].process = pid;
	}
	inner().procs[slot] = UserProc {
		active: true,
		root: space.root(),
		code_phys: loaded.start,
		data_phys,
		kstack_top,
		thread,
	};
	Ok(thread)
}

fn user_proc(pid: u32) -> Option<UserProc> {
	let state = inner();
	let p = *state.procs.get(pid as usize)?;
	if p.active {
		Some(p)
	}
	else {
		None
	}
}

/// Physical frame mapped at `DATA_VA` in `pid`'s address space.
pub fn data_frame(pid: u32) -> Option<u64> {
	user_proc(pid).map(|p| p.data_phys)
}

/// Physical frame mapped at `CODE_VA` in `pid`'s address space.
pub fn code_frame(pid: u32) -> Option<u64> {
	user_proc(pid).map(|p| p.code_phys)
}

/// Translate a virtual address in `pid`'s address space.
pub fn proc_translate(pid: u32, va: u64) -> Option<u64> {
	let p = user_proc(pid)?;
	AddressSpace::from_root(p.root).translate(va)
}

/// Translate `va` and return its leaf permission bits in `pid`'s space.
pub fn proc_flags(pid: u32, va: u64) -> Option<(u64, u64)> {
	let p = user_proc(pid)?;
	AddressSpace::from_root(p.root).translate_flags(va)
}

/// Scheduler slot running `pid`, if any.
pub fn thread_for(pid: u32) -> Option<usize> {
	user_proc(pid).map(|p| p.thread)
}

/// Map `pages` 4 KiB pages from physical `phys` at user VA `va` in `pid`'s
/// address space (user read/write, non-executable). The display mechanism
/// maps the compositor's back buffer with this.
pub fn map_user_pages(pid: u32, va: u64, phys: u64, pages: usize) -> Result<(), &'static str> {
	if va & (FRAME_SIZE - 1) != 0 || phys & (FRAME_SIZE - 1) != 0 {
		return Err("unaligned user mapping");
	}
	if pages == 0 {
		return Err("empty user mapping");
	}
	let p = user_proc(pid).ok_or("no such user process")?;
	let frames = frame::global();
	let mut space = AddressSpace::from_root(p.root);
	for i in 0..pages {
		let offset = (i as u64) * FRAME_SIZE;
		space
			.map_page(frames, va + offset, phys + offset, PTE_USER | PTE_WRITE | PTE_NX)
			.map_err(|_| "map user page")?;
	}
	Ok(())
}

fn user_root(pid: usize) -> Option<u64> {
	if pid == 0 || pid >= MAX_USER_PROCS {
		return None;
	}
	let p = *inner().procs.get(pid)?;
	if p.active {
		Some(p.root)
	}
	else {
		None
	}
}

/// Called by `arch.rs` after every context switch on `cpu`: point that CPU's
/// TSS.RSP0 at the next user thread's kernel entry stack, or restore the
/// kernel identity root for a kernel thread.
pub fn on_thread_switch(cpu: usize, _prev: usize, next: usize) {
	let s = sched::sched();
	let pid = s.threads[next].process as usize;
	let current = unsafe { x86::read_cr3() };
	if let Some(root) = user_root(pid) {
		let p = inner().procs[pid];
		set_rsp0(cpu, p.kstack_top);
		if root != 0 && root != current {
			unsafe {
				x86::write_cr3(root);
			}
		}
		return;
	}
	let kroot = kernel_root();
	if kroot != 0 && kroot != current {
		unsafe {
			x86::write_cr3(kroot);
		}
	}
}

#[inline]
unsafe fn frame_get(frame: *mut u64, index: usize) -> u64 {
	ptr::read_volatile(frame.add(index))
}

#[inline]
unsafe fn frame_set(frame: *mut u64, index: usize, value: u64) {
	ptr::write_volatile(frame.add(index), value);
}

fn errno(e: IpcError) -> i64 {
	match e {
		IpcError::InvalidProcess => -1,
		IpcError::InvalidCapability => E_INVALID_CAPABILITY,
		IpcError::RightsDenied => E_RIGHTS_DENIED,
		IpcError::EndpointGone => -4,
		IpcError::QueueFull => -5,
		IpcError::QueueEmpty => -6,
		IpcError::TableFull => -7,
		IpcError::NoEndpoint => -8,
	}
}

fn handle_from(raw: u64) -> Option<u32> {
	if raw > u32::MAX as u64 {
		None
	}
	else {
		Some(raw as u32)
	}
}

fn write_user(space: &AddressSpace, va: u64, value: u64) -> bool {
	match space.translate_flags(va) {
		Some((page, flags)) if flags & PTE_USER != 0 && flags & PTE_WRITE != 0 => {
			let phys = page | (va & (FRAME_SIZE - 1));
			unsafe {
				ptr::write_volatile(phys as *mut u64, value);
			}
			true
		}
		_ => false,
	}
}

fn user_writable(space: &AddressSpace, va: u64) -> bool {
	match space.translate_flags(va) {
		Some((_, flags)) => flags & PTE_USER != 0 && flags & PTE_WRITE != 0,
		None => false,
	}
}

fn sys_send(pid: usize, handle: u64, words: [u64; 3]) -> i64 {
	let h = match handle_from(handle) {
		Some(h) => h,
		None => return E_INVALID_CAPABILITY,
	};
	match ipc().send(pid, h, words) {
		Ok(()) => 0,
		Err(e) => errno(e),
	}
}

fn sys_send_cap(pid: usize, handle: u64, cap_handle: u64, rights: u64, word: u64) -> i64 {
	let (h, ch) = match (handle_from(handle), handle_from(cap_handle)) {
		(Some(h), Some(ch)) => (h, ch),
		_ => return E_INVALID_CAPABILITY,
	};
	if rights > u32::MAX as u64 {
		return E_RIGHTS_DENIED;
	}
	match ipc().send_cap(pid, h, [word, 0, 0], ch, rights as u32) {
		Ok(()) => 0,
		Err(e) => errno(e),
	}
}

/// `j_sched_set_priority`: the scheduler enforces the `PRIORITY_GRANT` rule
/// (`sched::sys_sched_set_priority`); ring 3 only decodes the arguments.
fn sys_sched_set_priority(target: u64, jpn: u64, caps: u64) -> i64 {
	if jpn > u8::MAX as u64 {
		return E_OUT_OF_RANGE;
	}
	let caps = if caps > u32::MAX as u64 {
		u32::MAX
	}
	else {
		caps as u32
	};
	match sched::sched().sys_sched_set_priority(caps, target as usize, jpn as u8) {
		Ok(accepted) => accepted as i64,
		Err(priority::PriorityError::NoCapability) => E_NO_CAPABILITY,
		Err(priority::PriorityError::OutOfRange) => E_OUT_OF_RANGE,
		Err(priority::PriorityError::NotFound) => E_NOT_FOUND,
	}
}

fn sys_recv(pid: usize, handle: u64, out_va: u64) -> i64 {
	let root = match user_root(pid) {
		Some(r) => r,
		None => return -1,
	};
	let h = match handle_from(handle) {
		Some(h) => h,
		None => return E_INVALID_CAPABILITY,
	};
	let space = AddressSpace::from_root(root);
	if !user_writable(&space, out_va) || !user_writable(&space, out_va.wrapping_add(24)) {
		return -9;
	}
	match ipc().recv(pid, h) {
		Ok(rx) => {
			let cap = rx.cap_handle.map(|c| c as u64).unwrap_or(u64::MAX);
			let ok = write_user(&space, out_va, rx.words[0])
				&& write_user(&space, out_va.wrapping_add(8), rx.words[1])
				&& write_user(&space, out_va.wrapping_add(16), rx.words[2])
				&& write_user(&space, out_va.wrapping_add(24), cap);
			if ok {
				0
			}
			else {
				-9
			}
		}
		Err(e) => errno(e),
	}
}

fn yield_current(cpu: usize, frame: *mut u64) -> *mut u64 {
	let s = sched::sched();
	let cur = s.current_on(cpu);
	if s.threads[cur].state != ThreadState::Running {
		return frame;
	}
	s.threads[cur].state = ThreadState::Ready;
	let next = s.pick_next_for(cpu);
	if next == cur {
		s.threads[cur].state = ThreadState::Running;
		return frame;
	}
	s.threads[cur].saved_rsp = frame as u64;
	s.current[cpu] = next;
	s.threads[next].state = ThreadState::Running;
	s.switches = s.switches.saturating_add(1);
	on_thread_switch(cpu, cur, next);
	s.threads[next].saved_rsp as *mut u64
}

/// Rust side of the `int 0x80` syscall gate (`arch.rs`): decode the saved
/// register frame, validate and serve the call, and return the frame pointer
/// to resume (the same frame, except for a yield that switched threads).
pub fn syscall_dispatch(frame: *mut u64) -> *mut u64 {
	let cpu = crate::smp::this_cpu();
	let cur = sched::sched().current_on(cpu);
	let pid = sched::sched().threads[cur].process;
	let nr = unsafe { frame_get(frame, 14) };
	let a0 = unsafe { frame_get(frame, 8) };
	let a1 = unsafe { frame_get(frame, 9) };
	let a2 = unsafe { frame_get(frame, 12) };
	let a3 = unsafe { frame_get(frame, 5) };
	match nr {
		SYS_YIELD => {
			unsafe {
				frame_set(frame, 14, 0);
			}
			yield_current(cpu, frame)
		}
		SYS_SEND => {
			let ret = sys_send(pid as usize, a0, [a1, a2, a3]);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_SEND_CAP => {
			let ret = sys_send_cap(pid as usize, a0, a1, a2, a3);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_RECV => {
			let ret = sys_recv(pid as usize, a0, a1);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_SCHED_SET_PRIORITY => {
			let ret = sys_sched_set_priority(a0, a1, a3);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_DRIVER_BIND => {
			let ret = crate::driver_service::sys_bind(pid as usize, a0, a1);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_DRIVER_CHECK => {
			let ret = crate::driver_service::sys_check(pid as usize, a0, a1, a2, a3);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_DRIVER_IRQ => {
			let ret = crate::driver_service::sys_irq(pid as usize, a0);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_NET_BIND => {
			let ret = crate::net_service::sys_bind(pid as usize, a0, a3);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_NET_SOCKET => {
			let ret = crate::net_service::sys_socket(pid as usize, a0, a1, a3);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_NET_RECV => {
			let ret = crate::net_service::sys_recv(pid as usize, a0, a3);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_NET_SEND => {
			let ret = crate::net_service::sys_send(pid as usize, a0, a1, a3);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_DISPLAY_INFO => {
			let ret = crate::display::sys_display_info(pid as usize, a0, a1);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_DISPLAY_FLIP => {
			let ret = crate::display::sys_display_flip(pid as usize, a0, a1, a2);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_INPUT_READ => {
			let ret = crate::display::sys_input_read(pid as usize, a0, a1);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_MEDIA_ENDPOINT => {
			let ret = crate::media::sys_endpoint(pid as usize, a0, a1, a2);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_MEDIA_CONNECT => {
			let ret = crate::media::sys_connect(pid as usize, a0, a1, a2);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_MEDIA_BUFFER => {
			let ret = crate::media::sys_buffer(pid as usize, a0, a1, a2);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_MEDIA_ROUTE => {
			let ret = crate::media::sys_route(pid as usize, a0, a1, a2);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_MEDIA_CHECK => {
			let ret = crate::media::sys_check(pid as usize, a0, a1);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_MEDIA_RING => {
			let ret = crate::media::sys_ring(pid as usize, a0, a1, a2);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_MEDIA_RING_PUSH => {
			let ret = crate::media::sys_ring_push(pid as usize, a0, a1);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		SYS_MEDIA_CAPTURE => {
			let ret = crate::media::sys_capture(pid as usize, a0, a1);
			unsafe {
				frame_set(frame, 14, ret as u64);
			}
			frame
		}
		_ => {
			unsafe {
				frame_set(frame, 14, E_UNKNOWN_SYSCALL as u64);
			}
			frame
		}
	}
}
