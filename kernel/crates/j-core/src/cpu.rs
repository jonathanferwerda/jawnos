//! Minimum x86_64 port I/O and idle helpers; no external crates.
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

/// Let the CPU rest for a moment while the boot loop waits for a tick.
#[inline]
pub fn idle() {
	unsafe {
		asm!("pause", options(nomem, nostack, preserves_flags));
	}
}
