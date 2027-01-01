//! J block-device seam (docs/j-kernel.md parallel slice 2a).
//!
//! The generic interface between the kernel's storage mechanism and the
//! read-only seed filesystem: fixed 512-byte blocks, read and write. The
//! kernel later plugs a virtio-blk driver behind this trait and host tests use
//! the RAM-backed `MemBlockDevice`. No dependencies, no allocation.
#![cfg_attr(not(test), no_std)]

pub const BLOCK_SIZE: usize = 512;

/// A block-device failure; bounded so the kernel can print it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BlockError {
	/// The block index is past the device's last block.
	OutOfRange,
	/// A write was attempted on a read-only device.
	ReadOnly,
	/// The backing buffer is not a whole number of blocks.
	Device,
	/// The device reported an I/O failure.
	Io,
}

/// A device that reads and writes fixed 512-byte blocks.
pub trait BlockDevice {
	/// Number of 512-byte blocks the device holds.
	fn block_count(&self) -> usize;
	/// Read one block into `output`; fails with `OutOfRange` past the end.
	fn read_block(&mut self, index: usize, output: &mut [u8; BLOCK_SIZE]) -> Result<(), BlockError>;
	/// Write one block from `input`; fails with `OutOfRange` past the end.
	fn write_block(&mut self, index: usize, input: &[u8; BLOCK_SIZE]) -> Result<(), BlockError>;
}

/// A RAM-backed block device over a caller-owned byte buffer.
pub struct MemBlockDevice<'a> {
	data: &'a mut [u8],
}

impl<'a> MemBlockDevice<'a> {
	/// Wrap a buffer whose length is a non-zero multiple of `BLOCK_SIZE`.
	pub fn new(data: &'a mut [u8]) -> Result<Self, BlockError> {
		if data.is_empty() || data.len() % BLOCK_SIZE != 0 {
			return Err(BlockError::Device);
		}
		Ok(Self { data })
	}

	/// Zero every block.
	pub fn clear(&mut self) {
		for byte in self.data.iter_mut() {
			*byte = 0;
		}
	}
}

impl<'a> BlockDevice for MemBlockDevice<'a> {
	fn block_count(&self) -> usize {
		self.data.len() / BLOCK_SIZE
	}

	fn read_block(&mut self, index: usize, output: &mut [u8; BLOCK_SIZE]) -> Result<(), BlockError> {
		let start = index.checked_mul(BLOCK_SIZE).ok_or(BlockError::OutOfRange)?;
		let end = start.checked_add(BLOCK_SIZE).ok_or(BlockError::OutOfRange)?;
		if end > self.data.len() {
			return Err(BlockError::OutOfRange);
		}
		output.copy_from_slice(&self.data[start..end]);
		Ok(())
	}

	fn write_block(&mut self, index: usize, input: &[u8; BLOCK_SIZE]) -> Result<(), BlockError> {
		let start = index.checked_mul(BLOCK_SIZE).ok_or(BlockError::OutOfRange)?;
		let end = start.checked_add(BLOCK_SIZE).ok_or(BlockError::OutOfRange)?;
		if end > self.data.len() {
			return Err(BlockError::OutOfRange);
		}
		self.data[start..end].copy_from_slice(input);
		Ok(())
	}
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn new_requires_whole_blocks() {
		let mut short = [0u8; BLOCK_SIZE - 1];
		assert_eq!(MemBlockDevice::new(&mut short).err(), Some(BlockError::Device));
		let mut empty: [u8; 0] = [];
		assert_eq!(MemBlockDevice::new(&mut empty).err(), Some(BlockError::Device));
		let mut one = [0u8; BLOCK_SIZE];
		assert!(MemBlockDevice::new(&mut one).is_ok());
	}

	#[test]
	fn reads_and_writes_blocks() {
		let mut data = vec![0u8; BLOCK_SIZE * 2];
		let mut device = MemBlockDevice::new(&mut data).unwrap();
		assert_eq!(device.block_count(), 2);
		let mut pattern = [0u8; BLOCK_SIZE];
		for (i, byte) in pattern.iter_mut().enumerate() {
			*byte = (i % 251) as u8;
		}
		device.write_block(1, &pattern).unwrap();
		let mut read = [0u8; BLOCK_SIZE];
		device.read_block(1, &mut read).unwrap();
		assert_eq!(read, pattern);
		device.read_block(0, &mut read).unwrap();
		assert_eq!(read, [0u8; BLOCK_SIZE]);
	}

	#[test]
	fn out_of_range_is_refused() {
		let mut data = vec![0u8; BLOCK_SIZE];
		let mut device = MemBlockDevice::new(&mut data).unwrap();
		let mut block = [0u8; BLOCK_SIZE];
		assert_eq!(device.read_block(1, &mut block).err(), Some(BlockError::OutOfRange));
		assert_eq!(device.write_block(1, &block).err(), Some(BlockError::OutOfRange));
		assert_eq!(device.read_block(usize::MAX, &mut block).err(), Some(BlockError::OutOfRange));
	}

	#[test]
	fn clear_zeroes_every_block() {
		let mut data = vec![0xAAu8; BLOCK_SIZE];
		let mut device = MemBlockDevice::new(&mut data).unwrap();
		device.clear();
		let mut block = [0xFFu8; BLOCK_SIZE];
		device.read_block(0, &mut block).unwrap();
		assert_eq!(block, [0u8; BLOCK_SIZE]);
	}
}
