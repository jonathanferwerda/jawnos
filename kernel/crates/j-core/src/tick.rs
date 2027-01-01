//! A monotonic tick from the x86_64 time-stamp counter.
//!
//! Slice 0 has no IDT, PIT or APIC timer setup yet; `rdtsc` is the hardware
//! timer the boot skeleton can read without taking over the firmware's
//! interrupt vectors. Slice 1 replaces this with the kernel's own timer.
use core::arch::asm;

/// Cycles between ticks: about 50 ms at a 1 GHz reference, fast enough that
/// the QEMU smoke test sees ticks and slow enough not to flood the serial line.
pub const TICK_CYCLES: u64 = 50_000_000;

/// How many ticks the boot skeleton reports before it idles.
pub const TICK_REPORT: u32 = 3;

/// Read the 64-bit time-stamp counter.
#[inline]
pub fn now() -> u64 {
	let low: u32;
	let high: u32;
	unsafe {
		asm!("rdtsc", out("eax") low, out("edx") high, options(nomem, nostack, preserves_flags));
	}
	((high as u64) << 32) | (low as u64)
}
