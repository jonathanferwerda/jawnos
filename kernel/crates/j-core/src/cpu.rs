//! Minimum x86_64 port I/O and idle helpers; no external crates.
//! Slice 1 moved the hardware primitives to the j-hal crate; these wrappers
//! keep the slice-0 call sites (serial, tick, boot loop) unchanged.
pub use j_hal::x86::{inb, outb};

/// Let the CPU rest for a moment while the boot loop waits for a tick.
#[inline]
pub fn idle() {
	j_hal::x86::pause();
}

/// Halt until the next interrupt (the scheduler idle loop after slice 1).
#[inline]
pub fn halt() {
	j_hal::x86::hlt();
}
