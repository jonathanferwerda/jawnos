//! J kernel core: the product-neutral boot mechanism.
//!
//! Slice 0 owns only what the boot skeleton needs: a COM1 serial console, a
//! monotonic tick read from the x86_64 time-stamp counter, a panic path that
//! writes to the console and idles, and the boot loop that prints the banner
//! and its ticks. No allocator, no drivers and no product code
//! (`docs/j-kernel.md`).
#![no_std]

pub mod cpu;
pub mod panics;
pub mod serial;
pub mod tick;

use core::fmt::Write;

/// Boot J: initialise the serial console, print the banner, report a few timer
/// ticks and then idle. Slice 0 has no scheduler yet, so the CPU becomes the
/// idle loop once the banner and ticks are out.
pub fn boot_main() -> ! {
	serial::init();
	let _ = writeln!(serial::Console, "J: boot");
	let mut last = tick::now();
	let mut count: u32 = 0;
	loop {
		let now = tick::now();
		if now.wrapping_sub(last) >= tick::TICK_CYCLES {
			last = now;
			count += 1;
			let _ = writeln!(serial::Console, "J: tick {}", count);
		}
		if count >= tick::TICK_REPORT {
			idle_forever();
		}
		cpu::idle();
	}
}

/// Park the CPU once slice 0 has printed its banner and ticks.
fn idle_forever() -> ! {
	loop {
		cpu::idle();
	}
}
