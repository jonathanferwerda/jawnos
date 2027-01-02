//! USB HID boot-protocol input decoder (`docs/j-kernel.md` Slice 5 follow-up,
//! job 00001338).
//!
//! The host-testable input seam that follows virtio-input: a USB HID keyboard
//! or mouse in boot protocol decodes into bounded [`InputEvent`]s that feed
//! [`InputQueue`](crate::InputQueue) and [`Keymap`](crate::Keymap). No_std and
//! allocation-free: every report decodes into a fixed-size [`HidEvents`].
//!
//! The keyboard report is the 8-byte boot report (modifier bitmask, reserved
//! byte, six HID usage codes on page 0x07); the mouse report is the 3-byte
//! boot report (button mask, signed X/Y) with an optional fourth wheel byte.
//! Only state changes emit events: a held key is not re-reported, a phantom
//! (ErrorRollOver, 0x01) or unmapped usage is ignored.

use crate::{Axis, InputEvent, SC_LALT, SC_LCTRL, SC_LSHIFT, SC_RSHIFT};

/// Keyboard boot-protocol report length.
pub const HID_KEYBOARD_REPORT_LEN: usize = 8;
/// Mouse boot-protocol report length (buttons, X, Y).
pub const HID_MOUSE_REPORT_LEN: usize = 3;
/// Mouse boot-protocol report with the wheel byte.
pub const HID_MOUSE_WHEEL_REPORT_LEN: usize = 4;
/// Longest decoded event list (8 modifier edges, 6 releases, 6 presses, sync).
pub const HID_MAX_EVENTS: usize = 24;

/// PC set-1 left GUI (Windows/Super) scancode.
pub const SC_LGUI: u16 = 0x5B;
/// PC set-1 right GUI scancode.
pub const SC_RGUI: u16 = 0x5C;

/// Left Ctrl modifier bit in the boot keyboard report.
pub const HID_MOD_LCTRL: u8 = 1 << 0;
/// Left Shift modifier bit.
pub const HID_MOD_LSHIFT: u8 = 1 << 1;
/// Left Alt modifier bit.
pub const HID_MOD_LALT: u8 = 1 << 2;
/// Left GUI modifier bit.
pub const HID_MOD_LGUI: u8 = 1 << 3;
/// Right Ctrl modifier bit.
pub const HID_MOD_RCTRL: u8 = 1 << 4;
/// Right Shift modifier bit.
pub const HID_MOD_RSHIFT: u8 = 1 << 5;
/// Right Alt modifier bit.
pub const HID_MOD_RALT: u8 = 1 << 6;
/// Right GUI modifier bit.
pub const HID_MOD_RGUI: u8 = 1 << 7;

/// Bounded list of decoded events.
#[derive(Clone, Copy, Debug)]
pub struct HidEvents {
	events: [InputEvent; HID_MAX_EVENTS],
	len: usize,
}

impl HidEvents {
	/// An empty event list.
	pub const fn new() -> HidEvents {
		HidEvents {
			events: [InputEvent::Sync; HID_MAX_EVENTS],
			len: 0,
		}
	}

	/// Events decoded so far.
	pub fn len(&self) -> usize {
		self.len
	}

	/// True when the report produced no event.
	pub fn is_empty(&self) -> bool {
		self.len == 0
	}

	/// The decoded events in order.
	pub fn as_slice(&self) -> &[InputEvent] {
		&self.events[..self.len]
	}

	fn push(&mut self, event: InputEvent) {
		if self.len < HID_MAX_EVENTS {
			self.events[self.len] = event;
			self.len += 1;
		}
	}

	fn finish(mut self, any: bool) -> HidEvents {
		if any {
			self.push(InputEvent::Sync);
		}
		self
	}
}

impl Default for HidEvents {
	fn default() -> Self {
		Self::new()
	}
}

/// Map a HID keyboard usage (page 0x07) to a PC set-1 scancode.
pub fn hid_usage_to_scancode(usage: u8) -> Option<u16> {
	let code: u16 = match usage {
		0x04..=0x1D => {
			const LETTERS: [u8; 26] = [
				0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32,
				0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C,
			];
			LETTERS[(usage - 0x04) as usize] as u16
		}
		0x1E..=0x27 => {
			const DIGITS: [u8; 10] = [0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B];
			DIGITS[(usage - 0x1E) as usize] as u16
		}
		0x28 => 0x1C,
		0x29 => 0x01,
		0x2A => 0x0E,
		0x2B => 0x0F,
		0x2C => 0x39,
		0x2D => 0x0C,
		0x2E => 0x0D,
		0x2F => 0x1A,
		0x30 => 0x1B,
		0x31 => 0x2B,
		0x33 => 0x27,
		0x34 => 0x28,
		0x35 => 0x29,
		0x36 => 0x33,
		0x37 => 0x34,
		0x38 => 0x35,
		0x39 => 0x3A,
		0x3A => 0x3B,
		0x3B => 0x3C,
		0x3C => 0x3D,
		0x3D => 0x3E,
		0x3E => 0x3F,
		0x3F => 0x40,
		0x40 => 0x41,
		0x41 => 0x42,
		0x42 => 0x43,
		0x43 => 0x44,
		0x44 => 0x57,
		0x45 => 0x58,
		0x49 => 0x52,
		0x4A => 0x47,
		0x4B => 0x49,
		0x4C => 0x53,
		0x4D => 0x4F,
		0x4E => 0x51,
		0x4F => 0x4D,
		0x50 => 0x4B,
		0x51 => 0x50,
		0x52 => 0x48,
		0xE0 | 0xE4 => SC_LCTRL as u16,
		0xE1 => SC_LSHIFT as u16,
		0xE2 | 0xE6 => SC_LALT as u16,
		0xE3 => SC_LGUI,
		0xE5 => SC_RSHIFT as u16,
		0xE7 => SC_RGUI,
		_ => return None,
	};
	Some(code)
}

fn modifier_scancode(bit: u8) -> Option<u16> {
	match bit {
		0 => Some(SC_LCTRL as u16),
		1 => Some(SC_LSHIFT as u16),
		2 => Some(SC_LALT as u16),
		3 => Some(SC_LGUI),
		4 => Some(SC_LCTRL as u16),
		5 => Some(SC_RSHIFT as u16),
		6 => Some(SC_LALT as u16),
		7 => Some(SC_RGUI),
		_ => None,
	}
}

/// Stateful USB HID boot-protocol keyboard decoder.
#[derive(Clone, Copy, Debug)]
pub struct HidKeyboard {
	mods: u8,
	keys: [u8; 6],
}

impl HidKeyboard {
	/// A keyboard with nothing held.
	pub const fn new() -> HidKeyboard {
		HidKeyboard {
			mods: 0,
			keys: [0u8; 6],
		}
	}

	/// Held modifier bitmask.
	pub fn modifiers(&self) -> u8 {
		self.mods
	}

	/// Held key usages.
	pub fn keys(&self) -> [u8; 6] {
		self.keys
	}

	/// Decode one 8-byte boot keyboard report into the events that changed.
	pub fn report(&mut self, report: &[u8; HID_KEYBOARD_REPORT_LEN]) -> HidEvents {
		let mut out = HidEvents::new();
		let mut any = false;
		let mods = report[0];
		let changed = self.mods ^ mods;
		if changed != 0 {
			for bit in 0..8u8 {
				if changed & (1 << bit) == 0 {
					continue;
				}
				if let Some(sc) = modifier_scancode(bit) {
					let pressed = mods & (1 << bit) != 0;
					out.push(if pressed {
						InputEvent::KeyPress(sc)
					}
					else {
						InputEvent::KeyRelease(sc)
					});
					any = true;
				}
			}
		}
		self.mods = mods;
		let mut next = [0u8; 6];
		next.copy_from_slice(&report[2..8]);
		for usage in self.keys {
			if usage == 0 || next.contains(&usage) {
				continue;
			}
			if let Some(sc) = hid_usage_to_scancode(usage) {
				out.push(InputEvent::KeyRelease(sc));
				any = true;
			}
		}
		for usage in next {
			if usage == 0 || self.keys.contains(&usage) {
				continue;
			}
			if let Some(sc) = hid_usage_to_scancode(usage) {
				out.push(InputEvent::KeyPress(sc));
				any = true;
			}
		}
		self.keys = next;
		out.finish(any)
	}
}

impl Default for HidKeyboard {
	fn default() -> Self {
		Self::new()
	}
}

/// Stateful USB HID boot-protocol mouse decoder.
#[derive(Clone, Copy, Debug)]
pub struct HidMouse {
	buttons: u8,
}

impl HidMouse {
	/// A mouse with no button held.
	pub const fn new() -> HidMouse {
		HidMouse { buttons: 0 }
	}

	/// Held button mask (bit 0 left, 1 right, 2 middle).
	pub fn buttons(&self) -> u8 {
		self.buttons
	}

	/// Decode one 3-byte boot mouse report (buttons, signed X, signed Y).
	pub fn report(&mut self, report: &[u8; HID_MOUSE_REPORT_LEN]) -> HidEvents {
		self.report_with_wheel(report, 0)
	}

	/// Decode the 4-byte boot report with its wheel byte.
	pub fn wheel_report(&mut self, report: &[u8; HID_MOUSE_WHEEL_REPORT_LEN]) -> HidEvents {
		let head = [report[0], report[1], report[2]];
		self.report_with_wheel(&head, report[3] as i8)
	}

	/// Decode a 3-byte report plus an explicit wheel delta.
	pub fn report_with_wheel(
		&mut self,
		report: &[u8; HID_MOUSE_REPORT_LEN],
		wheel: i8,
	) -> HidEvents {
		let mut out = HidEvents::new();
		let mut any = false;
		let buttons = report[0] & 0x07;
		let changed = self.buttons ^ buttons;
		if changed != 0 {
			for bit in 0..3u8 {
				if changed & (1 << bit) == 0 {
					continue;
				}
				let pressed = buttons & (1 << bit) != 0;
				out.push(InputEvent::PointerButton {
					button: bit,
					pressed,
				});
				any = true;
			}
		}
		self.buttons = buttons;
		let dx = report[1] as i8 as i32;
		let dy = report[2] as i8 as i32;
		if dx != 0 || dy != 0 {
			out.push(InputEvent::PointerMotion { dx, dy });
			any = true;
		}
		if wheel != 0 {
			out.push(InputEvent::Wheel {
				axis: Axis::Vertical,
				delta: wheel as i32,
			});
			any = true;
		}
		out.finish(any)
	}
}

impl Default for HidMouse {
	fn default() -> Self {
		Self::new()
	}
}

#[cfg(test)]
mod tests {
	use super::*;
	use crate::Keymap;

	#[test]
	fn hid_usage_table_maps_letters_digits_and_arrows() {
		assert_eq!(hid_usage_to_scancode(0x04), Some(0x1E));
		assert_eq!(hid_usage_to_scancode(0x1D), Some(0x2C));
		assert_eq!(hid_usage_to_scancode(0x1E), Some(0x02));
		assert_eq!(hid_usage_to_scancode(0x27), Some(0x0B));
		assert_eq!(hid_usage_to_scancode(0x28), Some(0x1C));
		assert_eq!(hid_usage_to_scancode(0x2B), Some(0x0F));
		assert_eq!(hid_usage_to_scancode(0x2C), Some(0x39));
		assert_eq!(hid_usage_to_scancode(0x4F), Some(0x4D));
		assert_eq!(hid_usage_to_scancode(0x52), Some(0x48));
		assert_eq!(hid_usage_to_scancode(0xE1), Some(0x2A));
		assert_eq!(hid_usage_to_scancode(0x00), None);
		assert_eq!(hid_usage_to_scancode(0x01), None);
		assert_eq!(hid_usage_to_scancode(0x65), None);
	}

	#[test]
	fn keyboard_report_decodes_modifiers_presses_and_releases() {
		let mut kb = HidKeyboard::new();
		let mut keymap = Keymap::pc_set1();
		// Left Shift down plus 'a' (usage 0x04).
		let press = [HID_MOD_LSHIFT, 0, 0x04, 0, 0, 0, 0, 0];
		let events = kb.report(&press);
		assert_eq!(
			events.as_slice(),
			&[
				InputEvent::KeyPress(SC_LSHIFT as u16),
				InputEvent::KeyPress(0x1E),
				InputEvent::Sync,
			]
		);
		let mut ch = None;
		for event in events.as_slice() {
			if let Some(out) = keymap.apply_event(*event).expect("event") {
				ch = out.ch;
			}
		}
		assert_eq!(ch, Some('A'));
		assert!(keymap.mods().shift);
		// The same report again is a held key: no events.
		assert!(kb.report(&press).is_empty());
		// Release everything.
		let release = [0u8; HID_KEYBOARD_REPORT_LEN];
		let events = kb.report(&release);
		assert_eq!(
			events.as_slice(),
			&[
				InputEvent::KeyRelease(SC_LSHIFT as u16),
				InputEvent::KeyRelease(0x1E),
				InputEvent::Sync,
			]
		);
		for event in events.as_slice() {
			keymap.apply_event(*event).expect("event");
		}
		assert!(!keymap.mods().shift);
		assert_eq!(kb.modifiers(), 0);
		assert_eq!(kb.keys(), [0u8; 6]);
	}

	#[test]
	fn keyboard_report_ignores_phantom_and_unmapped_usages() {
		let mut kb = HidKeyboard::new();
		// ErrorRollOver (0x01) and an unmapped usage produce no key event.
		let report = [0, 0, 0x01, 0x65, 0, 0, 0, 0];
		assert!(kb.report(&report).is_empty());
		let empty = [0u8; HID_KEYBOARD_REPORT_LEN];
		assert!(kb.report(&empty).is_empty());
		// A key held across reports is pressed once and released once.
		let held = [0, 0, 0x1E, 0x05, 0, 0, 0, 0];
		let first = kb.report(&held);
		assert_eq!(
			first.as_slice(),
			&[
				InputEvent::KeyPress(0x02),
				InputEvent::KeyPress(0x30),
				InputEvent::Sync,
			]
		);
		let again = [0, 0, 0x1E, 0, 0, 0, 0, 0];
		let second = kb.report(&again);
		assert_eq!(
			second.as_slice(),
			&[InputEvent::KeyRelease(0x30), InputEvent::Sync]
		);
	}

	#[test]
	fn mouse_report_decodes_buttons_motion_and_wheel() {
		let mut mouse = HidMouse::new();
		// Left button down, +5 X, -5 Y (0xFB).
		let press = [0x01, 0x05, 0xFB];
		let events = mouse.report(&press);
		assert_eq!(
			events.as_slice(),
			&[
				InputEvent::PointerButton {
					button: 0,
					pressed: true,
				},
				InputEvent::PointerMotion { dx: 5, dy: -5 },
				InputEvent::Sync,
			]
		);
		assert_eq!(mouse.buttons(), 0x01);
		// Held button with no motion emits nothing.
		assert!(mouse.report(&[0x01, 0, 0]).is_empty());
		// Release plus right button down, in one report.
		let swap = mouse.report(&[0x02, 0, 0]);
		assert_eq!(
			swap.as_slice(),
			&[
				InputEvent::PointerButton {
					button: 0,
					pressed: false,
				},
				InputEvent::PointerButton {
					button: 1,
					pressed: true,
				},
				InputEvent::Sync,
			]
		);
		// Wheel byte decodes as a vertical wheel step; a zero report is empty.
		let wheel = mouse.wheel_report(&[0x00, 0x00, 0x00, 0x01]);
		assert_eq!(
			wheel.as_slice(),
			&[
				InputEvent::PointerButton {
					button: 1,
					pressed: false,
				},
				InputEvent::Wheel {
					axis: Axis::Vertical,
					delta: 1,
				},
				InputEvent::Sync,
			]
		);
		assert!(mouse.report(&[0, 0, 0]).is_empty());
	}
}
