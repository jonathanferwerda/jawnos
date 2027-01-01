//! J input event queue, keymap and pointer state (`docs/j-kernel.md` parallel
//! slice 5b).
//!
//! No_std, no-dependency and allocation-free:
//!
//! - [`InputQueue`] is a bounded FIFO of [`InputEvent`]s (key press/release,
//!   pointer motion/button, wheel/axis and a `Sync` report boundary) with the
//!   overflow drop counted and reported (`dropped()`). The kernel-facing read
//!   seam is capability-gated: [`InputQueue::open_owner`] registers the
//!   input/compositor service token (`OP_READ | OP_INJECT | OP_GRANT`),
//!   [`InputQueue::attenuate`] delegates an attenuated token clipped to
//!   `OP_READ`/`OP_INJECT` (never `OP_GRANT`), [`InputQueue::inject`] needs
//!   `OP_INJECT` and [`InputQueue::read`] needs `OP_READ`, so a read-only
//!   consumer cannot inject events and a forged or unknown token is refused.
//! - [`Keymap`] maps PC set-1 scancodes to ASCII with a built-in US table and
//!   tracks shift/ctrl/alt modifier state from the modifier key events.
//! - [`PointerState`] accumulates motion clamped to the screen extent and
//!   maintains an 8-button mask.
#![cfg_attr(not(test), no_std)]

/// Events the bounded queue holds.
pub const MAX_EVENTS: usize = 64;
/// Capability slots the queue holds (owner + attenuated grants).
pub const MAX_CAPS: usize = 8;
/// Entries in one keymap table (PC set-1 scancodes).
pub const KEY_TABLE_LEN: usize = 128;

/// Operation right: read events from the queue.
pub const OP_READ: u32 = 1 << 0;
/// Operation right: inject events into the queue.
pub const OP_INJECT: u32 = 1 << 1;
/// Operation right: delegate an attenuated capability.
pub const OP_GRANT: u32 = 1 << 2;
/// Data rights (read and inject).
pub const OP_ALL: u32 = OP_READ | OP_INJECT;
/// Every right (owner token).
pub const OP_OWNER: u32 = OP_ALL | OP_GRANT;

/// PC set-1 scancodes for the modifier keys the keymap tracks.
pub const SC_LCTRL: u8 = 0x1D;
/// Left shift scancode.
pub const SC_LSHIFT: u8 = 0x2A;
/// Right shift scancode.
pub const SC_RSHIFT: u8 = 0x36;
/// Left alt scancode.
pub const SC_LALT: u8 = 0x38;

/// Bounded input error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InputError {
	/// The event queue is full; the pushed event was dropped.
	QueueFull,
	/// The event queue is empty.
	Empty,
	/// The scancode is not in the keymap.
	UnknownKey,
	/// The capability token or operation is refused.
	CapabilityDenied,
	/// A pointer coordinate or button is outside its bound.
	OutOfBounds,
	/// The capability table has no free slot.
	CapTableFull,
	/// The screen extent is zero.
	ZeroExtent,
}

impl InputError {
	/// Stable short code for kernel log lines and tests.
	pub fn code(self) -> &'static str {
		match self {
			InputError::QueueFull => "JINPUT_QUEUE_FULL",
			InputError::Empty => "JINPUT_EMPTY",
			InputError::UnknownKey => "JINPUT_UNKNOWN_KEY",
			InputError::CapabilityDenied => "JINPUT_CAPABILITY_DENIED",
			InputError::OutOfBounds => "JINPUT_OUT_OF_BOUNDS",
			InputError::CapTableFull => "JINPUT_CAP_TABLE_FULL",
			InputError::ZeroExtent => "JINPUT_ZERO_EXTENT",
		}
	}
}

/// Wheel axis.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Axis {
	/// Vertical wheel axis.
	Vertical,
	/// Horizontal wheel axis.
	Horizontal,
}

/// One input event; `Sync` marks the end of a device report.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum InputEvent {
	/// A key or button was pressed (keycode).
	KeyPress(u16),
	/// A key was released (keycode).
	KeyRelease(u16),
	/// Relative pointer motion.
	PointerMotion {
		/// Horizontal delta in pixels.
		dx: i32,
		/// Vertical delta in pixels.
		dy: i32,
	},
	/// A pointer button changed state (button 0–7).
	PointerButton {
		/// Button index (0–7).
		button: u8,
		/// True when pressed, false when released.
		pressed: bool,
	},
	/// Wheel/axis delta.
	Wheel {
		/// Axis the delta applies to.
		axis: Axis,
		/// Delta in wheel steps.
		delta: i32,
	},
	/// End of one device report.
	Sync,
}

/// A capability token naming which input operations the holder may perform.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct InputCap {
	/// Opaque token id.
	pub token: u64,
	/// Operations this token carries (`OP_READ`/`OP_INJECT`).
	pub ops: u32,
}

#[derive(Clone, Copy)]
struct CapSlot {
	used: bool,
	token: u64,
	ops: u32,
}

impl CapSlot {
	const EMPTY: CapSlot = CapSlot {
		used: false,
		token: 0,
		ops: 0,
	};
}

/// The bounded input event queue and its capability table.
pub struct InputQueue {
	events: [InputEvent; MAX_EVENTS],
	head: usize,
	len: usize,
	dropped: u64,
	caps: [CapSlot; MAX_CAPS],
}

impl InputQueue {
	/// An empty queue with no registered capabilities.
	pub const fn new() -> InputQueue {
		InputQueue {
			events: [InputEvent::Sync; MAX_EVENTS],
			head: 0,
			len: 0,
			dropped: 0,
			caps: [CapSlot::EMPTY; MAX_CAPS],
		}
	}

	/// Maximum events the queue holds.
	pub fn capacity(&self) -> usize {
		MAX_EVENTS
	}

	/// Events currently queued.
	pub fn len(&self) -> usize {
		self.len
	}

	/// True when no event is queued.
	pub fn is_empty(&self) -> bool {
		self.len == 0
	}

	/// True when the queue is full.
	pub fn is_full(&self) -> bool {
		self.len >= MAX_EVENTS
	}

	/// Events dropped because the queue was full.
	pub fn dropped(&self) -> u64 {
		self.dropped
	}

	/// The next event without removing it.
	pub fn peek(&self) -> Option<InputEvent> {
		if self.len == 0 {
			None
		}
		else {
			Some(self.events[self.head])
		}
	}

	/// Queue one event; when full the event is dropped, `dropped()` grows and
	/// `QueueFull` is returned.
	pub fn push(&mut self, event: InputEvent) -> Result<(), InputError> {
		if self.len >= MAX_EVENTS {
			self.dropped = self.dropped.saturating_add(1);
			return Err(InputError::QueueFull);
		}
		let tail = (self.head + self.len) % MAX_EVENTS;
		self.events[tail] = event;
		self.len += 1;
		Ok(())
	}

	/// Remove the next event, or `Empty`.
	pub fn pop(&mut self) -> Result<InputEvent, InputError> {
		if self.len == 0 {
			return Err(InputError::Empty);
		}
		let event = self.events[self.head];
		self.head = (self.head + 1) % MAX_EVENTS;
		self.len -= 1;
		Ok(event)
	}

	/// Drop every queued event (the drop counter is cumulative and unchanged).
	pub fn clear(&mut self) {
		self.head = 0;
		self.len = 0;
	}

	/// FIFO iteration over the queued events.
	pub fn iter(&self) -> EventIter<'_> {
		EventIter { queue: self, index: 0 }
	}

	fn find_cap(&self, token: u64) -> Option<usize> {
		self.caps.iter().position(|c| c.used && c.token == token)
	}

	fn check_cap(&self, cap: InputCap, needed: u32) -> Result<usize, InputError> {
		if cap.token == 0 {
			return Err(InputError::CapabilityDenied);
		}
		let slot = self
			.find_cap(cap.token)
			.ok_or(InputError::CapabilityDenied)?;
		if self.caps[slot].ops != cap.ops {
			return Err(InputError::CapabilityDenied);
		}
		if self.caps[slot].ops & needed != needed {
			return Err(InputError::CapabilityDenied);
		}
		Ok(slot)
	}

	/// Register the input/compositor owner token, carrying every right.
	pub fn open_owner(&mut self, token: u64) -> Result<InputCap, InputError> {
		if token == 0 || self.find_cap(token).is_some() {
			return Err(InputError::CapabilityDenied);
		}
		let slot = self
			.caps
			.iter()
			.position(|c| !c.used)
			.ok_or(InputError::CapTableFull)?;
		self.caps[slot] = CapSlot {
			used: true,
			token,
			ops: OP_OWNER,
		};
		Ok(InputCap {
			token,
			ops: OP_OWNER,
		})
	}

	/// Delegate an attenuated token: the caller must hold the live `OP_GRANT`
	/// capability; the child token carries only the requested subset of
	/// `OP_READ`/`OP_INJECT` (never `OP_GRANT`).
	pub fn attenuate(
		&mut self,
		caller: InputCap,
		token: u64,
		ops: u32,
	) -> Result<InputCap, InputError> {
		self.check_cap(caller, OP_GRANT)?;
		if token == 0 || self.find_cap(token).is_some() {
			return Err(InputError::CapabilityDenied);
		}
		if ops == 0 || ops & !OP_ALL != 0 {
			return Err(InputError::CapabilityDenied);
		}
		let parent_ops = self.caps[self.find_cap(caller.token).ok_or(InputError::CapabilityDenied)?].ops;
		let child_ops = ops & parent_ops & OP_ALL;
		if child_ops == 0 {
			return Err(InputError::CapabilityDenied);
		}
		let slot = self
			.caps
			.iter()
			.position(|c| !c.used)
			.ok_or(InputError::CapTableFull)?;
		self.caps[slot] = CapSlot {
			used: true,
			token,
			ops: child_ops,
		};
		Ok(InputCap {
			token,
			ops: child_ops,
		})
	}

	/// Revoke one live token (the caller must hold `OP_GRANT`).
	pub fn revoke(&mut self, caller: InputCap, token: u64) -> Result<(), InputError> {
		self.check_cap(caller, OP_GRANT)?;
		let slot = self.find_cap(token).ok_or(InputError::CapabilityDenied)?;
		self.caps[slot] = CapSlot::EMPTY;
		Ok(())
	}

	/// Inject one event into the queue (needs `OP_INJECT`).
	pub fn inject(&mut self, cap: InputCap, event: InputEvent) -> Result<(), InputError> {
		self.check_cap(cap, OP_INJECT)?;
		self.push(event)
	}

	/// Read the next event from the queue (needs `OP_READ`).
	pub fn read(&mut self, cap: InputCap) -> Result<InputEvent, InputError> {
		self.check_cap(cap, OP_READ)?;
		self.pop()
	}

	/// Live capability tokens (owner plus grants).
	pub fn cap_count(&self) -> usize {
		self.caps.iter().filter(|c| c.used).count()
	}
}

impl Default for InputQueue {
	fn default() -> Self {
		Self::new()
	}
}

/// FIFO iterator over queued events.
pub struct EventIter<'a> {
	queue: &'a InputQueue,
	index: usize,
}

impl<'a> Iterator for EventIter<'a> {
	type Item = InputEvent;

	fn next(&mut self) -> Option<InputEvent> {
		if self.index >= self.queue.len {
			return None;
		}
		let at = (self.queue.head + self.index) % MAX_EVENTS;
		self.index += 1;
		Some(self.queue.events[at])
	}
}

/// Modifier key state tracked by the keymap.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Modifiers {
	/// Shift is held.
	pub shift: bool,
	/// Control is held.
	pub ctrl: bool,
	/// Alt is held.
	pub alt: bool,
}

impl Modifiers {
	/// No modifier held.
	pub const NONE: Modifiers = Modifiers {
		shift: false,
		ctrl: false,
		alt: false,
	};
}

/// Result of one key event.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct KeyOutput {
	/// The translated ASCII character on a mapped key press (None for
	/// modifiers, releases or unmapped keys).
	pub ch: Option<char>,
	/// Modifier state after the event.
	pub mods: Modifiers,
}

/// A small bounded scancode-to-ASCII keymap with modifier state.
pub struct Keymap {
	normal: [u8; KEY_TABLE_LEN],
	shifted: [u8; KEY_TABLE_LEN],
	mods: Modifiers,
}

fn byte_char(byte: u8) -> Option<char> {
	if byte == 0 {
		None
	}
	else {
		core::char::from_u32(byte as u32)
	}
}

impl Keymap {
	/// An empty keymap (every scancode is `UnknownKey`).
	pub const fn new() -> Keymap {
		Keymap {
			normal: [0u8; KEY_TABLE_LEN],
			shifted: [0u8; KEY_TABLE_LEN],
			mods: Modifiers::NONE,
		}
	}

	/// The built-in US PC set-1 layout (digits, letters, punctuation, space,
	/// tab, enter, backspace and escape).
	pub const fn pc_set1() -> Keymap {
		let mut k = Keymap::new();
		k.normal[0x01] = 0x1B;
		k.shifted[0x01] = 0x1B;
		k.normal[0x02] = b'1';
		k.shifted[0x02] = b'!';
		k.normal[0x03] = b'2';
		k.shifted[0x03] = b'@';
		k.normal[0x04] = b'3';
		k.shifted[0x04] = b'#';
		k.normal[0x05] = b'4';
		k.shifted[0x05] = b'$';
		k.normal[0x06] = b'5';
		k.shifted[0x06] = b'%';
		k.normal[0x07] = b'6';
		k.shifted[0x07] = b'^';
		k.normal[0x08] = b'7';
		k.shifted[0x08] = b'&';
		k.normal[0x09] = b'8';
		k.shifted[0x09] = b'*';
		k.normal[0x0A] = b'9';
		k.shifted[0x0A] = b'(';
		k.normal[0x0B] = b'0';
		k.shifted[0x0B] = b')';
		k.normal[0x0C] = b'-';
		k.shifted[0x0C] = b'_';
		k.normal[0x0D] = b'=';
		k.shifted[0x0D] = b'+';
		k.normal[0x0E] = 0x08;
		k.shifted[0x0E] = 0x08;
		k.normal[0x0F] = 0x09;
		k.shifted[0x0F] = 0x09;
		k.normal[0x10] = b'q';
		k.shifted[0x10] = b'Q';
		k.normal[0x11] = b'w';
		k.shifted[0x11] = b'W';
		k.normal[0x12] = b'e';
		k.shifted[0x12] = b'E';
		k.normal[0x13] = b'r';
		k.shifted[0x13] = b'R';
		k.normal[0x14] = b't';
		k.shifted[0x14] = b'T';
		k.normal[0x15] = b'y';
		k.shifted[0x15] = b'Y';
		k.normal[0x16] = b'u';
		k.shifted[0x16] = b'U';
		k.normal[0x17] = b'i';
		k.shifted[0x17] = b'I';
		k.normal[0x18] = b'o';
		k.shifted[0x18] = b'O';
		k.normal[0x19] = b'p';
		k.shifted[0x19] = b'P';
		k.normal[0x1C] = 0x0A;
		k.shifted[0x1C] = 0x0A;
		k.normal[0x1E] = b'a';
		k.shifted[0x1E] = b'A';
		k.normal[0x1F] = b's';
		k.shifted[0x1F] = b'S';
		k.normal[0x20] = b'd';
		k.shifted[0x20] = b'D';
		k.normal[0x21] = b'f';
		k.shifted[0x21] = b'F';
		k.normal[0x22] = b'g';
		k.shifted[0x22] = b'G';
		k.normal[0x23] = b'h';
		k.shifted[0x23] = b'H';
		k.normal[0x24] = b'j';
		k.shifted[0x24] = b'J';
		k.normal[0x25] = b'k';
		k.shifted[0x25] = b'K';
		k.normal[0x26] = b'l';
		k.shifted[0x26] = b'L';
		k.normal[0x27] = b';';
		k.shifted[0x27] = b':';
		k.normal[0x28] = b'\'';
		k.shifted[0x28] = b'"';
		k.normal[0x29] = b'`';
		k.shifted[0x29] = b'~';
		k.normal[0x2B] = b'\\';
		k.shifted[0x2B] = b'|';
		k.normal[0x2C] = b'z';
		k.shifted[0x2C] = b'Z';
		k.normal[0x2D] = b'x';
		k.shifted[0x2D] = b'X';
		k.normal[0x2E] = b'c';
		k.shifted[0x2E] = b'C';
		k.normal[0x2F] = b'v';
		k.shifted[0x2F] = b'V';
		k.normal[0x30] = b'b';
		k.shifted[0x30] = b'B';
		k.normal[0x31] = b'n';
		k.shifted[0x31] = b'N';
		k.normal[0x32] = b'm';
		k.shifted[0x32] = b'M';
		k.normal[0x33] = b',';
		k.shifted[0x33] = b'<';
		k.normal[0x34] = b'.';
		k.shifted[0x34] = b'>';
		k.normal[0x35] = b'/';
		k.shifted[0x35] = b'?';
		k.normal[0x39] = b' ';
		k.shifted[0x39] = b' ';
		k
	}

	/// Current modifier state.
	pub fn mods(&self) -> Modifiers {
		self.mods
	}

	/// Clear every modifier.
	pub fn reset_mods(&mut self) {
		self.mods = Modifiers::NONE;
	}

	/// Translate one scancode with an explicit modifier state (no modifier
	/// key handling), refusing unmapped scancodes.
	pub fn map(&self, scancode: u8, mods: Modifiers) -> Result<char, InputError> {
		let index = scancode as usize;
		if index >= KEY_TABLE_LEN {
			return Err(InputError::UnknownKey);
		}
		let normal = self.normal[index];
		if normal == 0 {
			return Err(InputError::UnknownKey);
		}
		let byte = if mods.shift && self.shifted[index] != 0 {
			self.shifted[index]
		}
		else {
			normal
		};
		byte_char(byte).ok_or(InputError::UnknownKey)
	}

	/// Apply one key press/release: modifier keys update the modifier state,
	/// mapped keys translate to ASCII on press, and unmapped scancodes are
	/// refused with `UnknownKey` without changing state.
	pub fn key_event(&mut self, scancode: u16, pressed: bool) -> Result<KeyOutput, InputError> {
		if scancode > 0xFF {
			return Err(InputError::UnknownKey);
		}
		let sc = scancode as u8;
		match sc {
			SC_LSHIFT | SC_RSHIFT => {
				self.mods.shift = pressed;
				return Ok(KeyOutput {
					ch: None,
					mods: self.mods,
				});
			}
			SC_LCTRL => {
				self.mods.ctrl = pressed;
				return Ok(KeyOutput {
					ch: None,
					mods: self.mods,
				});
			}
			SC_LALT => {
				self.mods.alt = pressed;
				return Ok(KeyOutput {
					ch: None,
					mods: self.mods,
				});
			}
			_ => {}
		}
		let index = sc as usize;
		if index >= KEY_TABLE_LEN || self.normal[index] == 0 {
			return Err(InputError::UnknownKey);
		}
		if !pressed {
			return Ok(KeyOutput {
				ch: None,
				mods: self.mods,
			});
		}
		let byte = if self.mods.shift && self.shifted[index] != 0 {
			self.shifted[index]
		}
		else {
			self.normal[index]
		};
		Ok(KeyOutput {
			ch: byte_char(byte),
			mods: self.mods,
		})
	}

	/// Feed an [`InputEvent`]; key events go through `key_event`, other events
	/// return `Ok(None)`.
	pub fn apply_event(&mut self, event: InputEvent) -> Result<Option<KeyOutput>, InputError> {
		match event {
			InputEvent::KeyPress(code) => self.key_event(code, true).map(Some),
			InputEvent::KeyRelease(code) => self.key_event(code, false).map(Some),
			_ => Ok(None),
		}
	}
}

impl Default for Keymap {
	fn default() -> Self {
		Self::new()
	}
}

/// Pointer position clamped to a screen extent plus an 8-button mask.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PointerState {
	x: i32,
	y: i32,
	width: u32,
	height: u32,
	buttons: u8,
}

fn clamp_axis(value: i64, extent: u32) -> i32 {
	let max = (extent as i64 - 1).min(i32::MAX as i64);
	if value < 0 {
		0
	}
	else if value > max {
		max as i32
	}
	else {
		value as i32
	}
}

impl PointerState {
	/// A pointer at `(0, 0)` on a `width` x `height` screen; zero extent is
	/// refused.
	pub fn new(width: u32, height: u32) -> Result<PointerState, InputError> {
		if width == 0 || height == 0 {
			return Err(InputError::ZeroExtent);
		}
		Ok(PointerState {
			x: 0,
			y: 0,
			width,
			height,
			buttons: 0,
		})
	}

	/// Current position.
	pub fn position(&self) -> (i32, i32) {
		(self.x, self.y)
	}

	/// Screen width in pixels.
	pub fn width(&self) -> u32 {
		self.width
	}

	/// Screen height in pixels.
	pub fn height(&self) -> u32 {
		self.height
	}

	/// Button bitmask (bit 0 = left button).
	pub fn buttons(&self) -> u8 {
		self.buttons
	}

	/// Accumulate a relative motion, clamped to the screen extent.
	pub fn move_by(&mut self, dx: i32, dy: i32) -> (i32, i32) {
		let nx = self.x as i64 + dx as i64;
		let ny = self.y as i64 + dy as i64;
		self.x = clamp_axis(nx, self.width);
		self.y = clamp_axis(ny, self.height);
		(self.x, self.y)
	}

	/// Jump to an absolute position, refusing coordinates outside the extent.
	pub fn set_position(&mut self, x: i32, y: i32) -> Result<(i32, i32), InputError> {
		if x < 0
			|| y < 0
			|| x as i64 >= self.width as i64
			|| y as i64 >= self.height as i64
		{
			return Err(InputError::OutOfBounds);
		}
		self.x = x;
		self.y = y;
		Ok((self.x, self.y))
	}

	/// Set or clear one button (0–7), returning the new mask.
	pub fn button(&mut self, button: u8, pressed: bool) -> Result<u8, InputError> {
		if button >= 8 {
			return Err(InputError::OutOfBounds);
		}
		let bit = 1u8 << button;
		if pressed {
			self.buttons |= bit;
		}
		else {
			self.buttons &= !bit;
		}
		Ok(self.buttons)
	}

	/// Apply an input event; returns whether it changed pointer state.
	pub fn handle(&mut self, event: InputEvent) -> Result<bool, InputError> {
		match event {
			InputEvent::PointerMotion { dx, dy } => {
				self.move_by(dx, dy);
				Ok(true)
			}
			InputEvent::PointerButton { button, pressed } => {
				self.button(button, pressed)?;
				Ok(true)
			}
			_ => Ok(false),
		}
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn queue_push_pop_order_and_wrap() {
		let mut q = InputQueue::new();
		assert!(q.is_empty());
		assert_eq!(q.len(), 0);
		assert_eq!(q.capacity(), MAX_EVENTS);
		assert_eq!(q.pop(), Err(InputError::Empty));
		let events = [
			InputEvent::KeyPress(0x1E),
			InputEvent::PointerMotion { dx: 3, dy: -2 },
			InputEvent::PointerButton {
				button: 0,
				pressed: true,
			},
			InputEvent::Wheel {
				axis: Axis::Vertical,
				delta: -1,
			},
			InputEvent::Sync,
			InputEvent::KeyRelease(0x1E),
		];
		for (i, ev) in events.iter().enumerate() {
			assert!(q.push(*ev).is_ok(), "push {}", i);
		}
		assert_eq!(q.len(), events.len());
		assert_eq!(q.peek(), Some(events[0]));
		for ev in events {
			assert_eq!(q.pop(), Ok(ev));
		}
		assert!(q.is_empty());
		assert_eq!(q.pop(), Err(InputError::Empty));

		// FIFO wrap: fill, pop half, push more, then drain in order.
		for i in 0..MAX_EVENTS {
			assert_eq!(q.push(InputEvent::KeyPress(i as u16)), Ok(()));
		}
		assert!(q.is_full());
		for i in 0..MAX_EVENTS / 2 {
			assert_eq!(q.pop(), Ok(InputEvent::KeyPress(i as u16)));
		}
		for i in 0..MAX_EVENTS / 2 {
			assert_eq!(q.push(InputEvent::KeyRelease(i as u16)), Ok(()));
		}
		for i in 0..MAX_EVENTS / 2 {
			assert_eq!(
				q.pop(),
				Ok(InputEvent::KeyPress((MAX_EVENTS / 2 + i) as u16))
			);
		}
		for i in 0..MAX_EVENTS / 2 {
			assert_eq!(q.pop(), Ok(InputEvent::KeyRelease(i as u16)));
		}
		assert!(q.is_empty());

		let mut q2 = InputQueue::new();
		let expected = [
			InputEvent::KeyPress(1),
			InputEvent::Sync,
			InputEvent::KeyRelease(1),
		];
		for ev in expected {
			q2.push(ev).expect("push");
		}
		let mut seen = [InputEvent::Sync; 3];
		for (i, ev) in q2.iter().enumerate() {
			seen[i] = ev;
		}
		assert_eq!(seen, expected);
		assert_eq!(q2.iter().count(), 3);
		q2.clear();
		assert!(q2.is_empty());
		assert_eq!(q2.iter().count(), 0);
	}

	#[test]
	fn overflow_is_counted_and_reported() {
		let mut q = InputQueue::new();
		for _ in 0..MAX_EVENTS {
			assert_eq!(q.push(InputEvent::Sync), Ok(()));
		}
		assert!(q.is_full());
		for _ in 0..5 {
			assert_eq!(q.push(InputEvent::Sync), Err(InputError::QueueFull));
		}
		assert_eq!(q.dropped(), 5);
		assert_eq!(q.len(), MAX_EVENTS);
		assert_eq!(q.pop(), Ok(InputEvent::Sync));
		assert_eq!(q.push(InputEvent::Sync), Ok(()));
		assert_eq!(q.len(), MAX_EVENTS);
		assert_eq!(q.dropped(), 5);
		assert_eq!(InputError::QueueFull.code(), "JINPUT_QUEUE_FULL");
	}

	#[test]
	fn modifiers_and_key_translation() {
		let mut km = Keymap::pc_set1();
		assert_eq!(km.mods(), Modifiers::NONE);
		let out = km.key_event(SC_LSHIFT as u16, true).expect("shift press");
		assert_eq!(out.ch, None);
		assert!(out.mods.shift);
		assert_eq!(
			km.key_event(0x1E, true).expect("a press").ch,
			Some('A')
		);
		assert_eq!(
			km.key_event(0x02, true).expect("1 press").ch,
			Some('!')
		);
		km.key_event(SC_LSHIFT as u16, false).expect("shift release");
		assert!(!km.mods().shift);
		assert_eq!(
			km.key_event(0x1E, true).expect("a press").ch,
			Some('a')
		);
		assert_eq!(
			km.key_event(0x02, true).expect("1 press").ch,
			Some('1')
		);
		assert_eq!(km.key_event(0x1E, false).expect("a release").ch, None);
		km.key_event(SC_LCTRL as u16, true).expect("ctrl press");
		assert!(km.mods().ctrl);
		km.key_event(SC_LALT as u16, true).expect("alt press");
		assert!(km.mods().alt);
		assert_eq!(km.key_event(0x39, true).expect("space").ch, Some(' '));
		assert_eq!(km.key_event(0x1C, true).expect("enter").ch, Some('\n'));
		assert_eq!(
			km.key_event(0x0E, true).expect("backspace").ch,
			Some('\u{8}')
		);
		assert_eq!(km.key_event(0x7F, true), Err(InputError::UnknownKey));
		assert_eq!(km.key_event(0x7F, false), Err(InputError::UnknownKey));
		assert_eq!(km.key_event(0x1FF, true), Err(InputError::UnknownKey));
		assert_eq!(km.map(0x1E, Modifiers::NONE), Ok('a'));
		assert_eq!(
			km.map(
				0x1E,
				Modifiers {
					shift: true,
					..Modifiers::NONE
				}
			),
			Ok('A')
		);
		assert_eq!(km.map(0x27, Modifiers::NONE), Ok(';'));
		assert_eq!(
			km.map(
				0x27,
				Modifiers {
					shift: true,
					..Modifiers::NONE
				}
			),
			Ok(':')
		);
		assert_eq!(km.map(0x7F, Modifiers::NONE), Err(InputError::UnknownKey));
		km.reset_mods();
		assert_eq!(km.mods(), Modifiers::NONE);

		let empty = Keymap::new();
		assert_eq!(empty.map(0x1E, Modifiers::NONE), Err(InputError::UnknownKey));
		let mut km2 = Keymap::pc_set1();
		assert_eq!(
			km2.apply_event(InputEvent::KeyPress(0x21)),
			Ok(Some(KeyOutput {
				ch: Some('f'),
				mods: Modifiers::NONE
			}))
		);
		assert_eq!(km2.apply_event(InputEvent::Sync), Ok(None));
		assert_eq!(
			km2.apply_event(InputEvent::KeyPress(0x7F)),
			Err(InputError::UnknownKey)
		);
	}

	#[test]
	fn pointer_clamps_to_extent_and_buttons() {
		assert_eq!(PointerState::new(0, 10).unwrap_err(), InputError::ZeroExtent);
		assert_eq!(PointerState::new(10, 0).unwrap_err(), InputError::ZeroExtent);
		let mut p = PointerState::new(100, 50).expect("pointer");
		assert_eq!((p.width(), p.height()), (100, 50));
		assert_eq!(p.position(), (0, 0));
		assert_eq!(p.move_by(10, 5), (10, 5));
		assert_eq!(p.move_by(-100, -100), (0, 0));
		assert_eq!(p.move_by(i32::MAX, i32::MAX), (99, 49));
		assert_eq!(p.move_by(-50, -50), (49, 0));
		assert_eq!(p.set_position(10, 20), Ok((10, 20)));
		assert_eq!(p.set_position(-1, 0), Err(InputError::OutOfBounds));
		assert_eq!(p.set_position(100, 0), Err(InputError::OutOfBounds));
		assert_eq!(p.set_position(0, 50), Err(InputError::OutOfBounds));
		assert_eq!(p.button(0, true), Ok(0b0000_0001));
		assert_eq!(p.button(7, true), Ok(0b1000_0001));
		assert_eq!(p.button(0, false), Ok(0b1000_0000));
		assert_eq!(p.button(8, true), Err(InputError::OutOfBounds));
		assert_eq!(
			p.handle(InputEvent::PointerMotion { dx: 5, dy: 5 }),
			Ok(true)
		);
		assert_eq!(p.position(), (15, 25));
		assert_eq!(
			p.handle(InputEvent::PointerButton {
				button: 1,
				pressed: true
			}),
			Ok(true)
		);
		assert_eq!(p.buttons(), 0b1000_0010);
		assert_eq!(p.handle(InputEvent::Sync), Ok(false));
		assert_eq!(p.handle(InputEvent::KeyPress(0x1E)), Ok(false));
	}

	#[test]
	fn capability_read_cannot_inject_and_wrong_token_refused() {
		let mut q = InputQueue::new();
		let owner = q.open_owner(0xC0FFEE).expect("owner");
		assert_eq!(owner.ops, OP_OWNER);
		assert_eq!(
			q.open_owner(0xC0FFEE).unwrap_err(),
			InputError::CapabilityDenied
		);
		assert_eq!(q.open_owner(0).unwrap_err(), InputError::CapabilityDenied);
		let reader = q.attenuate(owner, 0x1001, OP_READ).expect("reader");
		assert_eq!(reader.ops, OP_READ);
		let injector = q.attenuate(owner, 0x1002, OP_INJECT).expect("injector");
		assert_eq!(injector.ops, OP_INJECT);
		let ev = InputEvent::KeyPress(0x1E);
		assert_eq!(
			q.inject(reader, ev),
			Err(InputError::CapabilityDenied)
		);
		assert_eq!(q.inject(injector, ev), Ok(()));
		assert_eq!(q.read(injector), Err(InputError::CapabilityDenied));
		assert_eq!(q.read(reader), Ok(ev));
		assert_eq!(q.read(reader), Err(InputError::Empty));
		let both = q
			.attenuate(owner, 0x1003, OP_READ | OP_INJECT)
			.expect("both");
		assert_eq!(both.ops, OP_READ | OP_INJECT);
		assert_eq!(q.inject(both, InputEvent::Sync), Ok(()));
		assert_eq!(q.read(both), Ok(InputEvent::Sync));
		// Unknown and zero tokens are refused.
		let wrong = InputCap {
			token: 0xDEAD,
			ops: OP_READ,
		};
		assert_eq!(q.read(wrong), Err(InputError::CapabilityDenied));
		assert_eq!(q.inject(wrong, ev), Err(InputError::CapabilityDenied));
		let zero = InputCap {
			token: 0,
			ops: OP_READ,
		};
		assert_eq!(q.read(zero), Err(InputError::CapabilityDenied));
		// A forged wider ops mask on a read-only token is refused.
		let forged = InputCap {
			token: reader.token,
			ops: OP_INJECT,
		};
		assert_eq!(q.inject(forged, ev), Err(InputError::CapabilityDenied));
		assert_eq!(q.read(forged), Err(InputError::CapabilityDenied));
		// The raw kernel push is readable through the seam.
		q.push(InputEvent::Wheel {
			axis: Axis::Horizontal,
			delta: 3,
		})
		.expect("push");
		assert_eq!(
			q.read(reader),
			Ok(InputEvent::Wheel {
				axis: Axis::Horizontal,
				delta: 3
			})
		);
		assert_eq!(
			InputError::CapabilityDenied.code(),
			"JINPUT_CAPABILITY_DENIED"
		);
	}

	#[test]
	fn capability_attenuation_and_revoke() {
		let mut q = InputQueue::new();
		let owner = q.open_owner(0xABC).expect("owner");
		let child = q
			.attenuate(owner, 0x10, OP_READ | OP_INJECT)
			.expect("child");
		assert_eq!(child.ops, OP_READ | OP_INJECT);
		// A delegated token carries no OP_GRANT and cannot delegate.
		assert_eq!(
			q.attenuate(child, 0x11, OP_READ),
			Err(InputError::CapabilityDenied)
		);
		assert_eq!(
			q.attenuate(owner, 0x12, OP_GRANT),
			Err(InputError::CapabilityDenied)
		);
		assert_eq!(
			q.attenuate(owner, 0x12, 0),
			Err(InputError::CapabilityDenied)
		);
		assert_eq!(
			q.attenuate(owner, 0, OP_READ),
			Err(InputError::CapabilityDenied)
		);
		assert_eq!(
			q.attenuate(owner, 0x10, OP_READ),
			Err(InputError::CapabilityDenied)
		);
		{
			let forged = InputCap {
				token: 77,
				ops: OP_OWNER,
			};
			assert_eq!(
				q.attenuate(forged, 0x13, OP_READ),
				Err(InputError::CapabilityDenied)
			);
		}
		assert_eq!(q.cap_count(), 2);
		q.revoke(owner, child.token).expect("revoke child");
		assert_eq!(q.cap_count(), 1);
		assert_eq!(q.read(child), Err(InputError::CapabilityDenied));
		assert_eq!(q.revoke(owner, child.token), Err(InputError::CapabilityDenied));
		for i in 2..=(MAX_CAPS as u64) {
			assert!(
				q.attenuate(owner, 0x100 + i, OP_READ).is_ok(),
				"cap {}",
				i
			);
		}
		assert_eq!(q.cap_count(), MAX_CAPS);
		assert_eq!(
			q.attenuate(owner, 0x999, OP_READ),
			Err(InputError::CapTableFull)
		);
		assert_eq!(InputError::CapTableFull.code(), "JINPUT_CAP_TABLE_FULL");
	}
}
