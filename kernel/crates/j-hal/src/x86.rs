//! x86_64 port I/O, control-register and time primitives, written as inline
//! assembly so j-core stays a dependency-free `no_std` kernel.
use core::arch::asm;

/// Write one byte to an x86 I/O port.
#[inline]
pub unsafe fn outb(port: u16, value: u8) {
	asm!("out dx, al", in("dx") port, in("al") value, options(nomem, nostack, preserves_flags));
}

/// Read one byte from an x86 I/O port.
#[inline]
pub unsafe fn inb(port: u16) -> u8 {
	let value: u8;
	asm!("in al, dx", out("al") value, in("dx") port, options(nomem, nostack, preserves_flags));
	value
}

/// Write one 16-bit word to an x86 I/O port.
#[inline]
pub unsafe fn outw(port: u16, value: u16) {
	asm!("out dx, ax", in("dx") port, in("ax") value, options(nomem, nostack, preserves_flags));
}

/// Read one 16-bit word from an x86 I/O port.
#[inline]
pub unsafe fn inw(port: u16) -> u16 {
	let value: u16;
	asm!("in ax, dx", out("ax") value, in("dx") port, options(nomem, nostack, preserves_flags));
	value
}

/// Write one 32-bit doubleword to an x86 I/O port.
#[inline]
pub unsafe fn outl(port: u16, value: u32) {
	asm!("out dx, eax", in("dx") port, in("eax") value, options(nomem, nostack, preserves_flags));
}

/// Read one 32-bit doubleword from an x86 I/O port.
#[inline]
pub unsafe fn inl(port: u16) -> u32 {
	let value: u32;
	asm!("in eax, dx", out("eax") value, in("dx") port, options(nomem, nostack, preserves_flags));
	value
}

/// Let the CPU rest for a moment without giving up the core.
#[inline]
pub fn pause() {
	unsafe {
		asm!("pause", options(nomem, nostack, preserves_flags));
	}
}

/// Halt until the next interrupt. Callers enable interrupts first.
#[inline]
pub fn hlt() {
	unsafe {
		asm!("hlt", options(nomem, nostack, preserves_flags));
	}
}

/// Disable maskable interrupts on this CPU.
#[inline]
pub unsafe fn cli() {
	asm!("cli", options(nomem, nostack, preserves_flags));
}

/// Enable maskable interrupts on this CPU.
#[inline]
pub unsafe fn sti() {
	asm!("sti", options(nomem, nostack, preserves_flags));
}

/// True when maskable interrupts are currently enabled (RFLAGS.IF).
#[inline]
pub fn interrupts_enabled() -> bool {
	let flags: u64;
	unsafe {
		asm!("pushfq; pop {}", out(reg) flags, options(nomem, nostack, preserves_flags));
	}
	flags & (1 << 9) != 0
}

/// Read the 64-bit time-stamp counter.
#[inline]
pub fn rdtsc() -> u64 {
	let low: u32;
	let high: u32;
	unsafe {
		asm!("rdtsc", out("eax") low, out("edx") high, options(nomem, nostack, preserves_flags));
	}
	((high as u64) << 32) | (low as u64)
}

/// Read one model-specific register.
#[inline]
pub unsafe fn rdmsr(msr: u32) -> u64 {
	let low: u32;
	let high: u32;
	asm!("rdmsr", in("ecx") msr, out("eax") low, out("edx") high, options(nomem, nostack, preserves_flags));
	((high as u64) << 32) | (low as u64)
}

/// Write one model-specific register.
#[inline]
pub unsafe fn wrmsr(msr: u32, value: u64) {
	asm!(
		"wrmsr",
		in("ecx") msr,
		in("eax") value as u32,
		in("edx") (value >> 32) as u32,
		options(nomem, nostack, preserves_flags)
	);
}

/// Read CR3 (the current page-table root).
#[inline]
pub unsafe fn read_cr3() -> u64 {
	let value: u64;
	asm!("mov {}, cr3", out(reg) value, options(nomem, nostack, preserves_flags));
	value
}

/// Load CR3 (switch the active page-table root).
#[inline]
pub unsafe fn write_cr3(value: u64) {
	asm!("mov cr3, {}", in(reg) value, options(nostack, preserves_flags));
}

/// Invalidate one TLB entry for a virtual address.
#[inline]
pub unsafe fn invlpg(virt: u64) {
	asm!("invlpg [{}]", in(reg) virt, options(nomem, nostack, preserves_flags));
}

/// Issue a software interrupt on the given constant vector.
#[inline]
pub unsafe fn int_const<const VECTOR: u8>() {
	asm!("int {}", const VECTOR, options(nomem, nostack, preserves_flags));
}

/// Read the current code-segment selector (the live GDT entry our code runs
/// under; slice 1 keeps the firmware GDT and points IDT gates at this CS).
#[inline]
pub fn current_cs() -> u16 {
	let cs: u16;
	unsafe {
		asm!("mov {0:x}, cs", out(reg) cs, options(nomem, nostack, preserves_flags));
	}
	cs
}

/// Read the current stack-segment selector.
#[inline]
pub fn current_ss() -> u16 {
	let ss: u16;
	unsafe {
		asm!("mov {0:x}, ss", out(reg) ss, options(nomem, nostack, preserves_flags));
	}
	ss
}

/// Load the GDT through its pointer and reload every segment register.
#[inline]
pub unsafe fn lgdt(ptr: *const u8) {
	asm!("lgdt [{}]", in(reg) ptr, options(readonly, nostack, preserves_flags));
}

/// Load the IDT through its pointer.
#[inline]
pub unsafe fn lidt(ptr: *const u8) {
	asm!("lidt [{}]", in(reg) ptr, options(readonly, nostack, preserves_flags));
}
