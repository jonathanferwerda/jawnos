//! The J panic path: write the panic to the serial console and idle.
use core::fmt::Write;
use core::panic::PanicInfo;

#[panic_handler]
fn panic(info: &PanicInfo) -> ! {
	let _ = writeln!(crate::serial::Console, "J: panic: {}", info);
	loop {
		crate::cpu::idle();
	}
}
