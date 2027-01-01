//! A monotonic tick from the x86_64 time-stamp counter.
//!
//! Slice 0 has no IDT, PIT or APIC timer setup yet; `rdtsc` is the hardware
//! timer the boot skeleton can read without taking over the firmware's
//! interrupt vectors. Slice 1 adds the kernel's own PIT timer (`timer.rs`);
//! this source stays as the boot-skeleton reference tick.
/// Cycles between ticks: about 50 ms at a 1 GHz reference, fast enough that
/// the QEMU smoke test sees ticks and slow enough not to flood the serial line.
pub const TICK_CYCLES: u64 = 50_000_000;

/// How many ticks the boot skeleton reports before it idles.
pub const TICK_REPORT: u32 = 3;

/// Read the 64-bit time-stamp counter.
#[inline]
pub fn now() -> u64 {
	j_hal::x86::rdtsc()
}
