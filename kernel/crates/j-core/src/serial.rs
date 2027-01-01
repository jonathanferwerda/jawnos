//! COM1 serial console (0x3F8), the boot skeleton's output device.
//!
//! A legacy 16550 UART works under OVMF/QEMU (`-serial stdio`) and on a real
//! PC without any firmware protocol, so slice 0 needs no UEFI console service.
use core::fmt::{self, Write};

const COM1: u16 = 0x3F8;

/// Initialise COM1: divisor 3 (38400 8N1), FIFO on, no interrupt use.
pub fn init() {
	unsafe {
		crate::cpu::outb(COM1 + 1, 0x00); // disable interrupts
		crate::cpu::outb(COM1 + 3, 0x80); // enable DLAB (set baud divisor)
		crate::cpu::outb(COM1 + 0, 0x03); // divisor 3 => 38400 baud
		crate::cpu::outb(COM1 + 1, 0x00);
		crate::cpu::outb(COM1 + 3, 0x03); // 8 bits, no parity, one stop bit
		crate::cpu::outb(COM1 + 2, 0xC7); // FIFO on, clear, 14-byte threshold
		crate::cpu::outb(COM1 + 4, 0x0B); // IRQs enabled, RTS/DSR set
	}
}

/// Write one byte, waiting for the transmit holding register to be empty.
pub fn write_byte(byte: u8) {
	unsafe {
		while crate::cpu::inb(COM1 + 5) & 0x20 == 0 {
			crate::cpu::idle();
		}
		crate::cpu::outb(COM1, byte);
	}
}

/// The kernel's `core::fmt::Write` console; newlines expand to CRLF.
pub struct Console;

impl Write for Console {
	fn write_str(&mut self, text: &str) -> fmt::Result {
		for byte in text.bytes() {
			if byte == b'\n' {
				write_byte(b'\r');
			}
			write_byte(byte);
		}
		Ok(())
	}
}
