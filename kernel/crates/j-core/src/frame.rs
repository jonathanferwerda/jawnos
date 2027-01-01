//! Physical frame allocator: a bitmap over one usable physical region.
//!
//! Slice 1 has no heap and no boot allocator; the boot loader hands a free
//! conventional-memory region (from the UEFI memory map) to `init`, and the
//! kernel hands out 4 KiB frames from a fixed bitmap in `.bss` until the page
//! allocator and slab allocator arrive in a later slice (`docs/j-kernel.md`).
use core::ptr;

/// Bytes per physical frame.
pub const FRAME_SIZE: u64 = 4096;
/// log2 of FRAME_SIZE.
pub const FRAME_SHIFT: u32 = 12;
/// Bitmap capacity: 2048 × 64 bits = 131 072 frames = 512 MiB of identity RAM.
pub const BITMAP_WORDS: usize = 2048;
/// Largest physical region the allocator can track.
pub const MAX_FRAMES: usize = BITMAP_WORDS * 64;

/// Why a frame operation was refused.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FrameError {
	/// The address is not page aligned.
	NotAligned,
	/// The address is outside the tracked region, or was never allocated.
	OutOfRange,
	/// No free frame is left in the region.
	OutOfMemory,
}

/// A deterministic bitmap frame allocator over `[base, base + len)`.
pub struct FrameAllocator {
	base: u64,
	frames: usize,
	allocated: usize,
	hint: usize,
	bitmap: [u64; BITMAP_WORDS],
}

impl FrameAllocator {
	/// An empty allocator; call `init` with the usable region before use.
	pub const fn new() -> Self {
		FrameAllocator {
			base: 0,
			frames: 0,
			allocated: 0,
			hint: 0,
			bitmap: [0; BITMAP_WORDS],
		}
	}

	/// Track `[base, base + len)`, page-aligning the base down and ignoring a
	/// trailing partial frame or frames past the bitmap capacity.
	pub fn init(&mut self, base: u64, len: u64) {
		let base = base & !(FRAME_SIZE - 1);
		let mut frames = (len / FRAME_SIZE) as usize;
		if frames > MAX_FRAMES {
			frames = MAX_FRAMES;
		}
		for word in self.bitmap.iter_mut() {
			*word = 0;
		}
		self.base = base;
		self.frames = frames;
		self.allocated = 0;
		self.hint = 0;
	}

	/// The first tracked physical address.
	pub fn base(&self) -> u64 {
		self.base
	}

	/// One past the last tracked physical address.
	pub fn end(&self) -> u64 {
		self.base + (self.frames as u64) * FRAME_SIZE
	}

	/// Number of trackable frames.
	pub fn frame_count(&self) -> usize {
		self.frames
	}

	/// Number of frames handed out.
	pub fn allocated_count(&self) -> usize {
		self.allocated
	}

	/// Number of frames still free.
	pub fn free_count(&self) -> usize {
		self.frames - self.allocated
	}

	/// True when `addr` is inside the tracked region.
	pub fn contains(&self, addr: u64) -> bool {
		addr >= self.base && addr < self.end() && (addr - self.base) % FRAME_SIZE == 0
	}

	/// True when the frame containing `addr` is allocated.
	pub fn is_allocated(&self, addr: u64) -> Option<bool> {
		if addr < self.base {
			return None;
		}
		let delta = addr - self.base;
		let idx = (delta / FRAME_SIZE) as usize;
		if idx >= self.frames {
			return None;
		}
		Some(self.raw_used(idx))
	}

	fn raw_used(&self, idx: usize) -> bool {
		(self.bitmap[idx / 64] >> (idx % 64)) & 1 != 0
	}

	fn set_used(&mut self, idx: usize, used: bool) {
		let word = &mut self.bitmap[idx / 64];
		let bit = 1u64 << (idx % 64);
		if used {
			*word |= bit;
		}
		else {
			*word &= !bit;
		}
	}

	/// Allocate one 4 KiB frame, returning its physical address.
	pub fn alloc(&mut self) -> Option<u64> {
		if self.frames == 0 || self.allocated >= self.frames {
			return None;
		}
		let start = self.hint % self.frames;
		for offset in 0..self.frames {
			let idx = (start + offset) % self.frames;
			if !self.raw_used(idx) {
				self.set_used(idx, true);
				self.allocated += 1;
				self.hint = (idx + 1) % self.frames;
				return Some(self.base + (idx as u64) * FRAME_SIZE);
			}
		}
		None
	}

	/// Allocate one frame and zero its 4 KiB.
	pub fn alloc_zeroed(&mut self) -> Option<u64> {
		let addr = self.alloc()?;
		unsafe {
			ptr::write_bytes(addr as *mut u8, 0, FRAME_SIZE as usize);
		}
		Some(addr)
	}

	/// Return a frame to the free pool.
	pub fn free(&mut self, addr: u64) -> Result<(), FrameError> {
		if addr & (FRAME_SIZE - 1) != 0 {
			return Err(FrameError::NotAligned);
		}
		if addr < self.base {
			return Err(FrameError::OutOfRange);
		}
		let idx = ((addr - self.base) / FRAME_SIZE) as usize;
		if idx >= self.frames || !self.raw_used(idx) {
			return Err(FrameError::OutOfRange);
		}
		self.set_used(idx, false);
		self.allocated -= 1;
		if idx < self.hint {
			self.hint = idx;
		}
		Ok(())
	}

	/// Allocate `count` physically contiguous frames (first-fit on the bitmap).
	pub fn alloc_contiguous(&mut self, count: usize) -> Option<u64> {
		if count == 0 || count > self.frames {
			return None;
		}
		let mut run = 0usize;
		for idx in 0..self.frames {
			if self.raw_used(idx) {
				run = 0;
				continue;
			}
			run += 1;
			if run == count {
				let first = idx + 1 - count;
				for i in first..=idx {
					self.set_used(i, true);
				}
				self.allocated += count;
				self.hint = (idx + 1) % self.frames;
				return Some(self.base + (first as u64) * FRAME_SIZE);
			}
		}
		None
	}

	/// The tracked physical region `(base, length)`.
	pub fn region(&self) -> (u64, u64) {
		(self.base, self.frames as u64 * FRAME_SIZE)
	}
}

impl Default for FrameAllocator {
	fn default() -> Self {
		FrameAllocator::new()
	}
}

static mut GLOBAL_FRAMES: FrameAllocator = FrameAllocator::new();

/// The kernel's one frame allocator (initialised by the boot path from the
/// UEFI conventional-memory region).
pub fn global() -> &'static mut FrameAllocator {
	unsafe { &mut *core::ptr::addr_of_mut!(GLOBAL_FRAMES) }
}
