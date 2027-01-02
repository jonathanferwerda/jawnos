//! User-space GPU stack model (Slice 8 on-hardware groundwork, job 00001375):
//! the bounded command ring a display service submits to the GPU model —
//! aperture buffer allocation, a rectangle fill into the current framebuffer
//! and a page flip — with the KMS state as authority. No allocation, no
//! device access; overflow, unknown buffers and bad rectangles are typed
//! refusals.
use crate::{GpuError, Kms, Mode};

/// Base of the display aperture in the model.
pub const APERTURE_BASE: u64 = 0xC000_0000;
/// Aperture size in bytes.
pub const MAX_APERTURE_BYTES: u64 = 64 * 1024 * 1024;
/// Bounded buffer table.
pub const MAX_BUFFERS: usize = 8;
/// Bounded command ring.
pub const MAX_RING: usize = 8;
/// Allocation/stride page granule.
pub const PAGE_BYTES: u64 = 4096;

/// One command in the stack's ring.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GpuCommand {
	/// Nothing.
	Nop,
	/// Allocate a buffer of `size` bytes under `handle`.
	Alloc {
		handle: u32,
		size: u32,
	},
	/// Fill a rectangle inside the current mode's framebuffer.
	DrawRect {
		handle: u32,
		x: u32,
		y: u32,
		width: u32,
		height: u32,
		color: u32,
	},
	/// Page-flip the display to the allocated buffer `handle`.
	Flip {
		handle: u32,
	},
}

/// One allocated aperture buffer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GpuBuffer {
	pub handle: u32,
	pub addr: u64,
	pub size: u32,
	pub used: bool,
}

const EMPTY_BUFFER: GpuBuffer = GpuBuffer {
	handle: 0,
	addr: 0,
	size: 0,
	used: false,
};

/// The bounded GPU stack: aperture allocations, a command ring and the KMS
/// state the commands are checked against.
#[derive(Clone, Copy)]
pub struct GpuStack {
	buffers: [GpuBuffer; MAX_BUFFERS],
	ring: [Option<GpuCommand>; MAX_RING],
	ring_len: usize,
	next_addr: u64,
	executed: u32,
	flips: u32,
	width: u32,
	height: u32,
	kms: Kms,
}

impl GpuStack {
	/// An empty stack over the aperture.
	pub const fn new() -> GpuStack {
		GpuStack {
			buffers: [EMPTY_BUFFER; MAX_BUFFERS],
			ring: [None; MAX_RING],
			ring_len: 0,
			next_addr: APERTURE_BASE,
			executed: 0,
			flips: 0,
			width: 0,
			height: 0,
			kms: Kms::new(),
		}
	}

	/// Set the display mode (delegates to the KMS model); draws are bounded
	/// by this mode.
	pub fn set_mode(&mut self, mode: Mode, fb_base: u64, stride: u32) -> Result<(), GpuError> {
		self.kms.set_mode(mode, fb_base, stride)?;
		self.width = mode.width;
		self.height = mode.height;
		Ok(())
	}

	/// Queued commands.
	pub fn ring_len(&self) -> usize {
		self.ring_len
	}

	/// Submit one command; refused with `QueueFull` when the ring is full.
	pub fn submit(&mut self, command: GpuCommand) -> Result<(), GpuError> {
		if self.ring_len >= MAX_RING {
			return Err(GpuError::QueueFull);
		}
		self.ring[self.ring_len] = Some(command);
		self.ring_len += 1;
		Ok(())
	}

	/// Execute the oldest queued command; answers how many commands have been
	/// executed in total.
	pub fn execute_next(&mut self) -> Result<u32, GpuError> {
		if self.ring_len == 0 {
			return Err(GpuError::RingEmpty);
		}
		let command = match self.ring[0] {
			Some(c) => c,
			None => return Err(GpuError::BadCommand),
		};
		let mut i = 1;
		while i < self.ring_len {
			self.ring[i - 1] = self.ring[i];
			i += 1;
		}
		self.ring[self.ring_len - 1] = None;
		self.ring_len -= 1;
		match command {
			GpuCommand::Nop => {}
			GpuCommand::Alloc { handle, size } => {
				if handle == 0 || size == 0 || self.buffers.iter().any(|b| b.used && b.handle == handle) {
					return Err(GpuError::BadCommand);
				}
				let aligned = (size as u64 + PAGE_BYTES - 1) & !(PAGE_BYTES - 1);
				if aligned > MAX_APERTURE_BYTES
					|| self.next_addr.saturating_add(aligned) > APERTURE_BASE + MAX_APERTURE_BYTES
				{
					return Err(GpuError::ApertureFull);
				}
				let slot = self
					.buffers
					.iter()
					.position(|b| !b.used)
					.ok_or(GpuError::ApertureFull)?;
				self.buffers[slot] = GpuBuffer {
					handle,
					addr: self.next_addr,
					size,
					used: true,
				};
				self.next_addr += aligned;
			}
			GpuCommand::DrawRect { handle, x, y, width, height, .. } => {
				if !self.buffers.iter().any(|b| b.used && b.handle == handle) {
					return Err(GpuError::BadCommand);
				}
				if self.width == 0 || self.height == 0 {
					return Err(GpuError::NoModeSet);
				}
				if width == 0 || height == 0 {
					return Err(GpuError::BadCommand);
				}
				if x.checked_add(width).map_or(true, |right| right > self.width)
					|| y.checked_add(height).map_or(true, |bottom| bottom > self.height)
				{
					return Err(GpuError::BadCommand);
				}
			}
			GpuCommand::Flip { handle } => {
				let addr = self
					.buffers
					.iter()
					.find(|b| b.used && b.handle == handle)
					.map(|b| b.addr)
					.ok_or(GpuError::BadCommand)?;
				self.kms.page_flip(addr)?;
				self.flips = self.flips.saturating_add(1);
			}
		}
		self.executed = self.executed.saturating_add(1);
		Ok(self.executed)
	}

	/// Commands executed so far.
	pub fn executed(&self) -> u32 {
		self.executed
	}

	/// Page flips executed.
	pub fn flips(&self) -> u32 {
		self.flips
	}

	/// The allocated buffer for `handle`, if any.
	pub fn buffer(&self, handle: u32) -> Option<GpuBuffer> {
		self.buffers.iter().find(|b| b.used && b.handle == handle).copied()
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	fn mode_720p() -> Mode {
		Mode {
			width: 1280,
			height: 720,
			refresh_mhz: 60_000,
			preferred: true,
		}
	}

	#[test]
	fn gpu_stack_allocates_draws_and_flips_within_the_aperture() {
		let mut stack = GpuStack::new();
		// Empty ring refuses execution.
		assert_eq!(stack.execute_next(), Err(GpuError::RingEmpty));
		// Draw before a mode is set is refused.
		stack.submit(GpuCommand::Alloc { handle: 1, size: 1280 * 720 * 4 }).unwrap();
		assert_eq!(stack.execute_next(), Ok(1));
		let buf = stack.buffer(1).unwrap();
		assert_eq!(buf.addr, APERTURE_BASE);
		assert_eq!(buf.size, 1280 * 720 * 4);
		stack.submit(GpuCommand::DrawRect { handle: 1, x: 0, y: 0, width: 64, height: 64, color: 0xffff_ffff }).unwrap();
		assert_eq!(stack.execute_next(), Err(GpuError::NoModeSet));
		// A framebuffer can be the allocated buffer (page-aligned address).
		let fb = stack.buffer(1).unwrap().addr;
		stack.set_mode(mode_720p(), fb, 5120).unwrap();
		stack.submit(GpuCommand::DrawRect { handle: 1, x: 0, y: 0, width: 64, height: 64, color: 0xffff_ffff }).unwrap();
		stack.submit(GpuCommand::DrawRect { handle: 1, x: 1200, y: 700, width: 80, height: 20, color: 0 }).unwrap();
		assert_eq!(stack.execute_next(), Ok(2));
		assert_eq!(stack.execute_next(), Ok(3));
		stack.submit(GpuCommand::Flip { handle: 1 }).unwrap();
		assert_eq!(stack.execute_next(), Ok(4));
		assert_eq!(stack.flips(), 1);
		stack.submit(GpuCommand::Nop).unwrap();
		assert_eq!(stack.execute_next(), Ok(5));
		assert_eq!(stack.executed(), 5);
	}

	#[test]
	fn gpu_stack_refuses_bad_commands_and_overflows() {
		let mut stack = GpuStack::new();
		// Bad allocations: zero handle, zero size, duplicate handle.
		stack.submit(GpuCommand::Alloc { handle: 0, size: 4096 }).unwrap();
		assert_eq!(stack.execute_next(), Err(GpuError::BadCommand));
		stack.submit(GpuCommand::Alloc { handle: 2, size: 0 }).unwrap();
		assert_eq!(stack.execute_next(), Err(GpuError::BadCommand));
		stack.submit(GpuCommand::Alloc { handle: 2, size: 4096 }).unwrap();
		assert_eq!(stack.execute_next(), Ok(1));
		stack.submit(GpuCommand::Alloc { handle: 2, size: 4096 }).unwrap();
		assert_eq!(stack.execute_next(), Err(GpuError::BadCommand));
		// Unknown buffer draws and flips are refused.
		stack.set_mode(mode_720p(), 0x2000_0000, 5120).unwrap();
		stack.submit(GpuCommand::DrawRect { handle: 9, x: 0, y: 0, width: 1, height: 1, color: 0 }).unwrap();
		assert_eq!(stack.execute_next(), Err(GpuError::BadCommand));
		stack.submit(GpuCommand::Flip { handle: 9 }).unwrap();
		assert_eq!(stack.execute_next(), Err(GpuError::BadCommand));
		// Draws outside the mode or with zero size are refused.
		stack.submit(GpuCommand::DrawRect { handle: 2, x: 1270, y: 0, width: 20, height: 10, color: 0 }).unwrap();
		assert_eq!(stack.execute_next(), Err(GpuError::BadCommand));
		stack.submit(GpuCommand::DrawRect { handle: 2, x: 0, y: 0, width: 0, height: 10, color: 0 }).unwrap();
		assert_eq!(stack.execute_next(), Err(GpuError::BadCommand));
		// Ring bound: MAX_RING queued commands, the next submit is refused.
		for _ in 0..MAX_RING {
			stack.submit(GpuCommand::Nop).unwrap();
		}
		assert_eq!(stack.submit(GpuCommand::Nop), Err(GpuError::QueueFull));
		// Aperture bound: a 64 MiB allocation fills the aperture; another fails.
		let mut full = GpuStack::new();
		full.submit(GpuCommand::Alloc { handle: 7, size: MAX_APERTURE_BYTES as u32 }).unwrap();
		assert_eq!(full.execute_next(), Ok(1));
		full.submit(GpuCommand::Alloc { handle: 8, size: 4096 }).unwrap();
		assert_eq!(full.execute_next(), Err(GpuError::ApertureFull));
		// Rounded-up allocation crossing the end of the aperture is refused.
		let mut edge = GpuStack::new();
		edge.submit(GpuCommand::Alloc { handle: 1, size: (MAX_APERTURE_BYTES - 4096 + 1) as u32 }).unwrap();
		assert_eq!(edge.execute_next(), Ok(1));
		edge.submit(GpuCommand::Alloc { handle: 2, size: 8192 }).unwrap();
		assert_eq!(edge.execute_next(), Err(GpuError::ApertureFull));
	}
}
