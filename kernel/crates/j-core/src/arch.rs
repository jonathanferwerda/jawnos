//! x86_64 IDT, PIC and PIT setup plus the timer and thread stubs.
//!
//! Slice 1 runs preemptive kernel threads on the firmware's 64-bit code
//! selector: the PIT fires vector 0x20 at `PIT_HZ`, `j_isr_timer` saves the
//! full register frame, calls `j_timer_interrupt` (which acks the PIC and runs
//! `sched::on_timer_tick`) and resumes the frame pointer returned in RAX. A
//! newly spawned thread's synthetic frame iretq's into `j_thread_trampoline`.
//!
//! The UEFI target uses the win64 C ABI for `extern "C"`: first argument in
//! RCX, second in RDX, and 32 bytes of shadow space before every call. The
//! stubs below follow that convention, and never print from interrupt context.
use core::arch::global_asm;
use core::mem::size_of;
use core::ptr;
use j_hal::x86;

/// Timer IRQ vector after the PIC remap (IRQ0).
pub const TIMER_VECTOR: u64 = 0x20;
/// PIT frequency in Hz.
pub const PIT_HZ: u16 = 100;

#[repr(C)]
#[derive(Clone, Copy)]
struct IdtEntry {
	offset_lo: u16,
	selector: u16,
	ist: u8,
	type_attr: u8,
	offset_mid: u16,
	offset_hi: u32,
	zero: u32,
}

impl IdtEntry {
	const ZERO: IdtEntry = IdtEntry {
		offset_lo: 0,
		selector: 0,
		ist: 0,
		type_attr: 0,
		offset_mid: 0,
		offset_hi: 0,
		zero: 0,
	};

	fn new(handler: u64, selector: u16, type_attr: u8) -> IdtEntry {
		IdtEntry {
			offset_lo: (handler & 0xFFFF) as u16,
			selector,
			ist: 0,
			type_attr,
			offset_mid: ((handler >> 16) & 0xFFFF) as u16,
			offset_hi: (handler >> 32) as u32,
			zero: 0,
		}
	}
}

#[repr(C, packed)]
struct IdtPointer {
	limit: u16,
	base: u64,
}

static mut IDT: [IdtEntry; 256] = [IdtEntry::ZERO; 256];

extern "C" {
	fn j_isr_timer();
	fn j_syscall_entry();
	fn j_thread_trampoline();
	fn j_ap_jump(entry: u64, arg: u64, stack_top: u64) -> !;
	static j_isr_exc_table: [u64; 32];
}

// The timer stub saves r15..rax (15 qwords) in low-to-high memory, then the
// CPU's RIP/CS/RFLAGS. After the Rust handler returns the replacement frame
// pointer in RAX, the epilogue restores exactly that frame and iretq's.
//
// j_isr_exc_<v> handles exception vectors 0..31: it prints the vector and
// halts forever (the kernel has no exception recovery in slice 1).
global_asm!(
	r#"
.section .text
.global j_isr_timer
j_isr_timer:
    push rax
    push rcx
    push rdx
    push rbx
    push rbp
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    push r12
    push r13
    push r14
    push r15
    mov rcx, rsp
    and rsp, -16
    sub rsp, 32
    call j_timer_interrupt
    mov rsp, rax
    mov ax, 0x23
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    pop r15
    pop r14
    pop r13
    pop r12
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rbp
    pop rbx
    pop rdx
    pop rcx
    pop rax
    iretq

.global j_thread_trampoline
j_thread_trampoline:
    xor rbp, rbp
    and rsp, -16
    sub rsp, 32
    call j_thread_start
    ud2

.global j_syscall_entry
j_syscall_entry:
    push rax
    push rcx
    push rdx
    push rbx
    push rbp
    push rsi
    push rdi
    push r8
    push r9
    push r10
    push r11
    push r12
    push r13
    push r14
    push r15
    mov rcx, rsp
    and rsp, -16
    sub rsp, 32
    call j_syscall_dispatch
    mov rsp, rax
    mov ax, 0x23
    mov ds, ax
    mov es, ax
    mov fs, ax
    mov gs, ax
    pop r15
    pop r14
    pop r13
    pop r12
    pop r11
    pop r10
    pop r9
    pop r8
    pop rdi
    pop rsi
    pop rbp
    pop rbx
    pop rdx
    pop rcx
    pop rax
    iretq

.global j_ap_jump
j_ap_jump:
    mov rax, rcx
    mov rsp, r8
    mov rcx, rdx
    jmp rax

.irp v, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
.global j_isr_exc_\v
j_isr_exc_\v:
    cli
    mov rdx, rsp
    mov rcx, \v
    and rsp, -16
    sub rsp, 32
    call j_exception_handler
.Lhalt_\v:
    hlt
    jmp .Lhalt_\v
.endr

.section .rodata
.align 8
.global j_isr_exc_table
j_isr_exc_table:
.irp v, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,28,29,30,31
.quad j_isr_exc_\v
.endr
"#
);

/// Address of the fresh-thread trampoline.
pub fn trampoline_addr() -> u64 {
	j_thread_trampoline as *const () as u64
}

/// Rust side of the exception stubs: print the vector, fault address and
/// instruction pointer, then halt forever.
#[no_mangle]
pub extern "C" fn j_exception_handler(vector: u64, frame: u64) -> ! {
	use core::fmt::Write;
	let fault: u64;
	unsafe {
		core::arch::asm!("mov {}, cr2", out(reg) fault);
	}
	// Exceptions that push an error code start the frame with it (vector 14 is
	// #PF); the rest start with RIP.
	let has_error = matches!(vector, 8 | 10 | 11 | 12 | 13 | 14 | 17 | 21 | 29 | 30);
	let (error, rip) = unsafe {
		if has_error {
			(
				*(frame as *const u64),
				*((frame + 8) as *const u64),
			)
		}
		else {
			(0u64, *(frame as *const u64))
		}
	};
	let _ = writeln!(
		crate::serial::Console,
		"J: exception {} at rsp {:#x} rip {:#x} cr2 {:#x} err {:#x}",
		vector, frame, rip, fault, error
	);
	loop {
		j_hal::x86::hlt();
	}
}

/// Rust side of the timer ISR: acknowledge the PIC and let the scheduler pick.
/// Runs with interrupts disabled on the current thread's stack; no logging.
/// A switch also re-points TSS.RSP0 and CR3 at the next thread (ring 3 or the
/// kernel identity root).
#[no_mangle]
pub extern "C" fn j_timer_interrupt(frame: *mut u64) -> *mut u64 {
	unsafe {
		x86::outb(0x20, 0x20); // EOI to the master PIC (BSP)
	}
	crate::smp::lapic_eoi();
	let cpu = crate::smp::this_cpu();
	if cpu != 0 {
		if let Some((entry, arg, stack_top)) = crate::smp::take_ap_jump() {
			crate::smp::silence_ap_interrupts();
			unsafe {
				j_ap_jump(entry, arg, stack_top)
			}
		}
	}
	crate::sched::lock();
	let prev = crate::sched::sched().current_on(cpu);
	let resumed = crate::sched::on_timer_tick_cpu(cpu, frame);
	let next = crate::sched::sched().current_on(cpu);
	if next != prev {
		crate::ring3::on_thread_switch(cpu, prev, next);
	}
	crate::sched::unlock();
	resumed
}

/// Rust side of the `int 0x80` syscall gate: serve one call on the current
/// user thread's kernel stack. Returns the frame pointer to resume. The
/// scheduler lock also serialises the capability IPC table across CPUs.
#[no_mangle]
pub extern "C" fn j_syscall_dispatch(frame: *mut u64) -> *mut u64 {
	crate::sched::lock();
	let next = crate::ring3::syscall_dispatch(frame);
	crate::sched::unlock();
	next
}

unsafe fn io_wait() {
	x86::outb(0x80, 0);
}

unsafe fn remap_pic() {
	x86::outb(0x20, 0x11);
	io_wait();
	x86::outb(0xA0, 0x11);
	io_wait();
	x86::outb(0x21, 0x20); // master: vectors 0x20..0x27
	io_wait();
	x86::outb(0xA1, 0x28); // slave: vectors 0x28..0x2F
	io_wait();
	x86::outb(0x21, 0x04);
	io_wait();
	x86::outb(0xA1, 0x02);
	io_wait();
	x86::outb(0x21, 0x01);
	io_wait();
	x86::outb(0xA1, 0x01);
	io_wait();
	x86::outb(0x21, 0xFF);
	x86::outb(0xA1, 0xFF);
}

unsafe fn program_pit(hz: u16) {
	let divisor = 1_193_182u32 / (hz as u32).max(1);
	x86::outb(0x43, 0x36); // channel 0, lobyte/hibyte, mode 3
	x86::outb(0x40, (divisor & 0xFF) as u8);
	x86::outb(0x40, ((divisor >> 8) & 0xFF) as u8);
}

/// Load the installed IDT on the calling CPU (the BSP builds it in
/// `init_interrupts`; an application processor calls this during bring-up).
pub fn load_idt() {
	unsafe {
		let idt = ptr::addr_of!(IDT) as u64;
		let idt_ptr = IdtPointer {
			limit: (size_of::<[IdtEntry; 256]>() - 1) as u16,
			base: idt,
		};
		x86::lidt(&idt_ptr as *const IdtPointer as *const u8);
	}
}

/// Build the IDT table for the live code selector (no loading, no PIC/PIT).
unsafe fn build_idt() {
	let cs = x86::current_cs();
	let idt = ptr::addr_of_mut!(IDT) as *mut IdtEntry;
	for i in 0..256 {
		ptr::write(idt.add(i), IdtEntry::ZERO);
	}
	let exc = ptr::addr_of!(j_isr_exc_table) as *const u64;
	for v in 0..32 {
		ptr::write(idt.add(v), IdtEntry::new(*exc.add(v), cs, 0x8E));
	}
	ptr::write(
		idt.add(TIMER_VECTOR as usize),
		IdtEntry::new(j_isr_timer as *const () as u64, cs, 0x8E),
	);
	// int 0x80 is a DPL 3 interrupt gate so ring-3 code can trap into J.
	ptr::write(
		idt.add(crate::ring3::SYSCALL_VECTOR as usize),
		IdtEntry::new(j_syscall_entry as *const () as u64, cs, 0xEE),
	);
}

/// Build and load the IDT without touching the PIC, the PIT or the interrupt
/// flag. Used by the warm-handoff path before it brings the AP online.
pub fn prepare_idt() {
	unsafe {
		build_idt();
		load_idt();
	}
}

/// Install the IDT (using the live code selector), remap the PIC, start the
/// PIT at `PIT_HZ` and enable interrupts on the BSP. Call after the scheduler
/// has its main thread.
pub fn init_interrupts() {
	unsafe {
		build_idt();
		load_idt();

		remap_pic();
		program_pit(PIT_HZ);
		x86::outb(0x21, 0xFE); // unmask IRQ0 only
		x86::outb(0xA1, 0xFF);
		x86::sti();
	}
}

/// Mask the timer and disable interrupts (used by tests that need to stop
/// preemption before tearing state down).
pub fn stop_interrupts() {
	unsafe {
		x86::cli();
		x86::outb(0x21, 0xFF);
	}
}
