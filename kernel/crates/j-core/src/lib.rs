//! J kernel core: the product-neutral kernel mechanisms.
//!
//! Slice 0 built the boot skeleton: COM1 serial, the time-stamp tick, the panic
//! path and the UEFI entry. Slice 1 adds the memory, scheduler and
//! capability-IPC mechanisms (`docs/j-kernel.md`):
//!
//! - `frame` — the physical frame allocator;
//! - `paging` — four-level page tables, per-process address spaces and the
//!   kernel identity map;
//! - `priority` — the J priority number (JPN 0–99), weights, touch leases and
//!   weighted CPU load;
//! - `sched` — the preemptive weighted-fair scheduler, RT class and thread
//!   model;
//! - `arch` — GDT/IDT/PIC/PIT and the timer/trampoline stubs;
//! - `ipc` — capability endpoints with no ambient authority;
//! - `elf` — the ELF64 image loader;
//! - `handoff_boot` — warm handoff to a staged kernel image (hot reload H2);
//! - `live_swap` — live core swap state transfer, ABI check and rollback (H3);
//! - `services` — privileged service reconnect block for the handoff (H4);
//! - `net_service` — the ring-3 network service and minimal stack (Slice 4);
//! - `vpn_bridge` — the kernel VPN transport bridge joining the net service to
//!   the `j-vpn-l3` interface (job 00001351);
//! - `ring3` — ring-3 user mode: our GDT/TSS, user address spaces and the
//!   `int 0x80` syscall path;
//! - `smp` — SMP after UP: the local APIC, the AP INIT/SIPI trampoline and
//!   per-CPU state;
//! - `selftest` — the boot-time checks the QEMU test asserts.
#![no_std]

pub mod arch;
pub mod cpu;
pub mod display;
pub mod driver_service;
pub mod drivers;
pub mod elf;
pub mod frame;
pub mod handoff_boot;
pub mod ipc;
pub mod live_swap;
pub mod media;
pub mod net_service;
pub mod paging;
pub mod panics;
pub mod priority;
pub mod ring3;
pub mod sched;
pub mod selftest;
pub mod serial;
pub mod services;
pub mod smp;
pub mod storage;
pub mod tick;
pub mod virtio_blk;
pub mod vpn_bridge;

use core::fmt::Write;

/// Boot J without a physical-memory region hint (used by the bare entry and
/// the slice-0 smoke path). The UEFI boot crate calls `boot_with_region`.
pub fn boot_main() -> ! {
	boot_with_region(None)
}

/// Boot J with the usable physical-memory region the loader found (base,
/// length). Prints the slice-0 banner and ticks, initialises the frame
/// allocator and kernel identity map, runs the slice-1 self-tests and idles.
pub fn boot_with_region(region: Option<(u64, u64)>) -> ! {
	boot_with_framebuffer(region, None)
}

/// Boot J with the physical-memory region and the firmware framebuffer the
/// UEFI loader found (Slice 5). A boot without a framebuffer behaves exactly
/// like `boot_with_region`.
pub fn boot_with_framebuffer(
	region: Option<(u64, u64)>,
	framebuffer: Option<display::BootFramebuffer>,
) -> ! {
	serial::init();
	display::set_boot_framebuffer(framebuffer);
	let _ = writeln!(serial::Console, "J: boot");
	let _ = writeln!(serial::Console, "J: build {}", handoff_boot::BUILD_TAG);
	let mut last = tick::now();
	let mut count: u32 = 0;
	while count < tick::TICK_REPORT {
		let now = tick::now();
		if now.wrapping_sub(last) >= tick::TICK_CYCLES {
			last = now;
			count += 1;
			let _ = writeln!(serial::Console, "J: tick {}", count);
		}
		cpu::idle();
	}
	match region {
		Some((base, len)) => frame::global().init(base, len),
		None => frame::global().init(16 * 1024 * 1024, 32 * 1024 * 1024),
	}
	let _kernel_root = paging::install_kernel_identity();
	ring3::init();
	if handoff_boot::boot_if_present() {
		let _ = writeln!(serial::Console, "J: ready");
		idle_forever();
	}
	// A QEMU --drivers run sets opt/j/fast so the boot skips the unrelated
	// selftest suite and reaches the driver-service proof quickly even on a
	// heavily loaded box; every other boot runs the full selftests.
	if storage::fw_file("opt/j/fast").is_none() {
		selftest::run_all();
	}
	storage::boot_if_present();
	virtio_blk::boot_if_present();
	drivers::boot_if_present();
	net_service::boot_if_present();
	display::boot_if_present();
	media::boot_if_present();
	let _ = writeln!(serial::Console, "J: ready");
	idle_forever()
}

/// Park the CPU after boot and its self-tests; the timer may still tick.
fn idle_forever() -> ! {
	loop {
		j_hal::x86::hlt();
	}
}
